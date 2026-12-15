//! Volatile in-memory Cluster message storage.

use super::activation_table::ActivationTable;
use super::{
    AcceptedRequest, ActivationId, ActivationLease, ActivationOutcome, ActivationPhase,
    ActivationStatus, ClaimOptions, ClaimToken, ClusterActivationStore, ClusterAddress,
    ClusterMessageStore, ClusterObserverId, ClusterOwner, ClusterRequestId, ClusterStoreError,
    CompletedReply, MessageAcceptance, MessageDisposition, MessageInspection, MessageScan,
    MessageStoreCapacity, ObserverCursor, OwnershipGeneration, PassivationOutcome, SavedChunk,
    SavedMessage, SavedMessageState, StoreCompletion, StoreMutation, StoreObservation,
};
use crate::effect_try_sync;
use crate::memory::{Bytes, MemoryError, SharedSlot};
use crate::{Effect, UtcMillis};
use std::num::{NonZeroU32, NonZeroU64};
use std::sync::Mutex;

mod prepared;
use prepared::{
    History, Observers, PreparedStorage, RecordIndex, RetainedBytes, StoredChunk, StoredReply,
    StoredRequest,
};
pub use prepared::{
    PreparedAcceptedRequest, PreparedClusterChunk, PreparedClusterClaim, PreparedClusterClaims,
    PreparedClusterMessageState, PreparedClusterObservation, PreparedClusterPayloadReservation,
    PreparedClusterReply, PreparedClusterSnapshot, PreparedClusterSnapshots,
    PreparedClusterStoreCapacity, PreparedClusterStoreError,
};

/// Type alias for message key in cluster memory store.
type MessageKey = (ClusterAddress, ClusterRequestId);

/// Variants of internal state used by cluster memory store.
enum InternalState {
    Pending,
    Claimed(ClaimToken),
    Completed {
        token: ClaimToken,
        reply: StoredReply,
        completed_at: UtcMillis,
        retained_until: UtcMillis,
    },
    DeadLetter {
        attempts: NonZeroU32,
    },
}

/// Typed observer state used by cluster memory store.
struct ObserverState {
    last_acknowledged: Option<NonZeroU64>,
    reply_acknowledged: bool,
}

/// Typed record used by cluster memory store.
struct Record {
    request: StoredRequest,
    order: NonZeroU64,
    attempts: Option<NonZeroU32>,
    state: InternalState,
    chunks: History,
    observers: Observers,
}

/// Typed memory state used by cluster memory store.
struct MemoryState {
    records: RecordIndex,
    prepared: Option<PreparedStorage>,
    current_owner: ActivationTable,
    next_order: Option<NonZeroU64>,
    next_claim_generation: Option<NonZeroU64>,
}

/// Regional store state handle preserving cloning refusals as typed `MemoryError`s.
enum StoreState {
    Live(SharedSlot<'static, Mutex<MemoryState>>),
    Refused(MemoryError),
}

impl StoreState {
    fn try_clone(&self) -> Result<SharedSlot<'static, Mutex<MemoryState>>, MemoryError> {
        match self {
            Self::Live(state) => state.try_clone(),
            Self::Refused(error) => Err(*error),
        }
    }

    const fn live(&self) -> Result<&SharedSlot<'static, Mutex<MemoryState>>, MemoryError> {
        match self {
            Self::Live(state) => Ok(state),
            Self::Refused(error) => Err(*error),
        }
    }
}

impl Clone for StoreState {
    fn clone(&self) -> Self {
        match self {
            Self::Live(state) => state.try_clone().map_or_else(Self::Refused, Self::Live),
            Self::Refused(error) => Self::Refused(*error),
        }
    }
}

/// Volatile in-process implementation of the stronger `ClusterMessageStore`
/// contract. It promises atomicity only inside this handle, never durability
/// or multi-process ownership coordination.
#[derive(Clone)]
pub struct MemoryClusterMessageStore {
    state: StoreState,
    capacity: MessageStoreCapacity,
}

/// Maps regional store-ownership refusal into the operation's error or defect channel.
trait StoreMemoryError: From<ClusterStoreError> + Send + 'static {
    fn memory_refusal<O: Send + 'static>(error: MemoryError) -> Effect<O, Self>;
}

impl StoreMemoryError for PreparedClusterStoreError {
    fn memory_refusal<O: Send + 'static>(error: MemoryError) -> Effect<O, Self> {
        crate::effect_fail! { error: Self::Memory(error), }
    }
}

impl StoreMemoryError for ClusterStoreError {
    fn memory_refusal<O: Send + 'static>(error: MemoryError) -> Effect<O, Self> {
        crate::effect_die! { defect: crate::Defect::from(error), }
    }
}

impl MemoryClusterMessageStore {
    /// Retain another handle to this cluster store with checked regional ownership.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional state slot cannot retain another handle.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: StoreState::Live(self.state.try_clone()?),
            capacity: self.capacity,
        })
    }

    ///
    /// # Type parameters
    /// - `I`: Bounds: `Send + 'static`.
    /// - `O`: Bounds: `Send + 'static`.
    ///
    /// # Parameters
    /// - `input` (`I`): Owned input decoded or consumed by this operation.
    /// - `mutate` (`impl FnOnce(&mut MemoryState, I) -> Result<O, E> + Send + 'static`): The mutate supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<O, E>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn transact<I: Send + 'static, O: Send + 'static, E: StoreMemoryError>(
        &self,
        input: I,
        mutate: impl FnOnce(&mut MemoryState, I) -> Result<O, E> + Send + 'static,
    ) -> Effect<O, E> {
        let state = match self.state.try_clone() {
            Ok(state) => state,
            Err(error) => return E::memory_refusal(error),
        };
        let pending = Mutex::new(Some((input, mutate)));
        effect_try_sync! { body: move || {
            let (input, mutate) = pending
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
                .ok_or(ClusterStoreError::InputConsumed)?;
            let mut state = state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            mutate(&mut state, input)
        }, on_error: std::convert::identity, }
    }
}

///
/// # Parameters
/// - `state` (`&InternalState`): Current or replacement state owned by this operation.
///
/// # Returns
/// Type: `MessageDisposition`.
/// Returns `MessageDisposition`.
const fn disposition(state: &InternalState) -> MessageDisposition {
    match state {
        InternalState::Pending => MessageDisposition::Pending,
        InternalState::Claimed(_) => MessageDisposition::Claimed,
        InternalState::Completed { .. } => MessageDisposition::Completed,
        InternalState::DeadLetter { .. } => MessageDisposition::DeadLetter,
    }
}

///
/// # Parameters
/// - `record` (`&Record`): The record supplied to this operation.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
fn acknowledged(record: &Record) -> bool {
    record
        .observers
        .iter()
        .all(|(_, observer)| observer.reply_acknowledged)
}

///
/// # Parameters
/// - `record` (`&Record`): The record supplied to this operation.
/// - `now` (`UtcMillis`): The caller-supplied current time.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
fn expiry(record: &Record, now: UtcMillis) -> bool {
    matches!(&record.state, InternalState::Completed { retained_until, .. }
        if now >= *retained_until)
        && acknowledged(record)
}

///
/// # Parameters
/// - `record` (`&Record`): The record supplied to this operation.
///
/// # Returns
/// Type: `SavedMessage`.
/// Returns `SavedMessage`.
fn recorded(record: &Record) -> SavedMessage {
    let state = match &record.state {
        InternalState::Pending => SavedMessageState::Pending,
        InternalState::Claimed(token) => SavedMessageState::Claimed(token.clone()),
        InternalState::Completed {
            reply,
            completed_at,
            retained_until,
            ..
        } => SavedMessageState::Completed {
            reply: reply.legacy(),
            completed_at: *completed_at,
            retained_until: *retained_until,
        },
        InternalState::DeadLetter { attempts } => SavedMessageState::DeadLetter {
            attempts: *attempts,
        },
    };
    SavedMessage {
        address: record.request.info.address.clone(),
        request: record.request.info.id.clone(),
        payload: record.request.payload.legacy(),
        accepted_at: record.request.info.accepted_at,
        policy: record.request.info.policy,
        state,
        chunks: record.chunks.iter().map(StoredChunk::legacy).collect(),
        observers: record
            .observers
            .iter()
            .map(|(observer, cursor)| ObserverCursor {
                observer: observer.clone(),
                last_acknowledged: cursor.last_acknowledged,
                reply_acknowledged: cursor.reply_acknowledged,
            })
            .collect(),
    }
}

///
/// # Type parameters
/// - `'a`: Lifetime parameter.
///
/// # Parameters
/// - `state` (`&'a mut MemoryState`): Current or replacement state owned by this operation.
/// - `token` (`&ClaimToken`): Fencing token that identifies the current claim or owner.
/// - `now` (`UtcMillis`): The caller-supplied current time.
///
/// # Returns
/// Type: `Result<&'a mut Record, ClusterStoreError>`.
fn verify_claim<'a>(
    records: &'a mut RecordIndex,
    current_owner: &ActivationTable,
    token: &ClaimToken,
    now: UtcMillis,
) -> Result<&'a mut Record, ClusterStoreError> {
    let key = (token.address.clone(), token.request.clone());
    if !current_owner.get(&token.address).is_some_and(|status| {
        status.phase == ActivationPhase::Active
            && status.lease.owner == token.owner
            && now < status.lease.lease_until
    }) {
        return Err(ClusterStoreError::WrongOwner);
    }
    let record = records
        .get_mut(&key)
        .ok_or(ClusterStoreError::MissingRequest)?;
    match &record.state {
        InternalState::Claimed(current) if current == token && now < token.lease_until => {
            Ok(record)
        }
        InternalState::Completed { .. } => Err(ClusterStoreError::AlreadyCompleted),
        InternalState::Pending | InternalState::Claimed(_) | InternalState::DeadLetter { .. } => {
            Err(ClusterStoreError::StaleClaim)
        }
    }
}

fn validate_claim_options(
    current_owner: &ActivationTable,
    options: &ClaimOptions,
) -> Result<(), ClusterStoreError> {
    if options.lease_until <= options.now {
        return Err(ClusterStoreError::LeaseNotAfterClaim);
    }
    let owner = &options.owner;
    let status = current_owner
        .get(&owner.address)
        .ok_or(ClusterStoreError::WrongOwner)?;
    if status.phase != ActivationPhase::Active
        || status.lease.owner != *owner
        || options.now >= status.lease.lease_until
    {
        return Err(ClusterStoreError::WrongOwner);
    }
    if options.lease_until > status.lease.lease_until {
        return Err(ClusterStoreError::ActivationLeaseExpired);
    }
    Ok(())
}

impl ClusterMessageStore for MemoryClusterMessageStore {
    /// Type alias for error in cluster memory store.
    type Error = PreparedClusterStoreError;

    ///
    /// # Parameters
    /// - `request` (`AcceptedRequest`): Typed request submitted to a handler or transport.
    ///
    /// # Returns
    /// Type: `Effect<MessageAcceptance, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn accept(&self, request: AcceptedRequest) -> Effect<MessageAcceptance, Self::Error> {
        let capacity = self.capacity;
        self.transact(request, move |state, request| {
            let AcceptedRequest {
                address,
                id,
                payload,
                idempotency_key,
                accepted_at,
                policy,
            } = request;
            prepared::accept_bytes(
                state,
                capacity,
                PreparedAcceptedRequest {
                    address,
                    id,
                    idempotency_key,
                    accepted_at,
                    policy,
                },
                RetainedBytes::Ordinary(payload),
            )
        })
    }

    ///
    /// # Parameters
    /// - `options` (`ClaimOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<PreparedClusterClaims, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn claim(&self, options: ClaimOptions) -> Effect<PreparedClusterClaims, Self::Error> {
        self.transact(options, prepared::claim)
    }

    ///
    /// # Parameters
    /// - `token` (`ClaimToken`): Fencing token that identifies the current claim or owner.
    /// - `chunk` (`SavedChunk`): The chunk supplied to this operation.
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    ///
    /// # Returns
    /// Type: `Effect<StoreMutation, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn save_chunk(
        &self,
        token: ClaimToken,
        chunk: SavedChunk,
        now: UtcMillis,
    ) -> Effect<StoreMutation, Self::Error> {
        self.transact((token, chunk, now), |state, (token, chunk, now)| {
            prepared::save_chunk_bytes(
                state,
                token,
                chunk.sequence,
                RetainedBytes::Ordinary(chunk.payload),
                now,
            )
        })
    }

    ///
    /// # Parameters
    /// - `completion` (`CompletedReply`): The completion supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<StoreCompletion, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn complete(&self, completion: CompletedReply) -> Effect<StoreCompletion, Self::Error> {
        self.transact(completion, |state, completion| {
            prepared::complete_bytes(
                state,
                completion.token,
                completion.reply.kind,
                RetainedBytes::Ordinary(completion.reply.payload),
                completion.completed_at,
            )
        })
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `request` (`ClusterRequestId`): Typed request submitted to a handler or transport.
    ///
    /// # Returns
    /// Type: `Effect<Option<SavedMessage>, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn inspect(
        &self,
        address: ClusterAddress,
        request: ClusterRequestId,
    ) -> Effect<Option<SavedMessage>, Self::Error> {
        self.transact((address, request), |state, key| {
            Ok(state.records.get(&key).map(recorded))
        })
    }

    ///
    /// # Parameters
    /// - `scan` (`MessageScan`): Bounded request for records in a selected state.
    ///
    /// # Returns
    /// Type: `Effect<MessageInspection, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn scan(&self, scan: MessageScan) -> Effect<MessageInspection, Self::Error> {
        self.transact(scan, |state, scan| {
            let mut messages = state
                .records
                .iter()
                .map(|(_, record)| record)
                .filter(|record| record.request.info.address == scan.address)
                .collect::<Vec<_>>();
            messages.sort_by_key(|record| record.order);
            Ok(MessageInspection {
                messages: messages
                    .into_iter()
                    .take(scan.limit.get())
                    .map(recorded)
                    .collect(),
            })
        })
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `request` (`ClusterRequestId`): Typed request submitted to a handler or transport.
    /// - `observer` (`ClusterObserverId`): Stable identity of the client observing recorded results.
    /// - `after` (`Option<NonZeroU64>`): Cursor or instant after which results are selected.
    ///
    /// # Returns
    /// Type: `Effect<StoreObservation, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn observe(
        &self,
        address: ClusterAddress,
        request: ClusterRequestId,
        observer: ClusterObserverId,
        after: Option<NonZeroU64>,
    ) -> Effect<StoreObservation, Self::Error> {
        self.transact(
            (address, request, observer, after),
            |state, (address, request, observer, after)| {
                let max_bytes = state.prepared.as_ref().map_or(Bytes::new(0), |store| {
                    store.capacity.identity_bytes_per_observer
                });
                let record = state
                    .records
                    .get_mut(&(address, request))
                    .ok_or(ClusterStoreError::MissingRequest)?;
                record.observers.insert(observer, max_bytes)?;
                let chunks = record
                    .chunks
                    .iter()
                    .filter(|chunk| after.is_none_or(|last| chunk.sequence > last))
                    .map(StoredChunk::legacy)
                    .collect();
                let reply = match &record.state {
                    InternalState::Completed { reply, .. } => Some(reply.legacy()),
                    InternalState::Pending
                    | InternalState::Claimed(_)
                    | InternalState::DeadLetter { .. } => None,
                };
                Ok(StoreObservation {
                    chunks,
                    reply,
                    disposition: disposition(&record.state),
                })
            },
        )
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `request` (`ClusterRequestId`): Typed request submitted to a handler or transport.
    /// - `observer` (`ClusterObserverId`): Stable identity of the client observing recorded results.
    /// - `sequence` (`NonZeroU64`): Ordered stream position used to reject gaps or duplicates.
    ///
    /// # Returns
    /// Type: `Effect<StoreMutation, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn acknowledge_chunk(
        &self,
        address: ClusterAddress,
        request: ClusterRequestId,
        observer: ClusterObserverId,
        sequence: NonZeroU64,
    ) -> Effect<StoreMutation, Self::Error> {
        self.transact(
            (address, request, observer, sequence),
            |state, (address, request, observer, sequence)| {
                let record = state
                    .records
                    .get_mut(&(address, request))
                    .ok_or(ClusterStoreError::MissingRequest)?;
                if usize::try_from(sequence.get())
                    .ok()
                    .is_none_or(|value| value > record.chunks.len())
                {
                    return Err(ClusterStoreError::InvalidAcknowledgement.into());
                }
                let cursor = record
                    .observers
                    .get_mut(&observer)
                    .ok_or(ClusterStoreError::InvalidAcknowledgement)?;
                if cursor
                    .last_acknowledged
                    .is_some_and(|last| sequence <= last)
                {
                    return Ok(StoreMutation::AlreadyStored);
                }
                cursor.last_acknowledged = Some(sequence);
                Ok(StoreMutation::Stored)
            },
        )
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `request` (`ClusterRequestId`): Typed request submitted to a handler or transport.
    /// - `observer` (`ClusterObserverId`): Stable identity of the client observing recorded results.
    ///
    /// # Returns
    /// Type: `Effect<StoreMutation, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn acknowledge_reply(
        &self,
        address: ClusterAddress,
        request: ClusterRequestId,
        observer: ClusterObserverId,
    ) -> Effect<StoreMutation, Self::Error> {
        self.transact(
            (address, request, observer),
            |state, (address, request, observer)| {
                let record = state
                    .records
                    .get_mut(&(address, request))
                    .ok_or(ClusterStoreError::MissingRequest)?;
                if !matches!(&record.state, InternalState::Completed { .. }) {
                    return Err(ClusterStoreError::InvalidAcknowledgement.into());
                }
                let cursor = record
                    .observers
                    .get_mut(&observer)
                    .ok_or(ClusterStoreError::InvalidAcknowledgement)?;
                if let Some(last) = record.chunks.last()
                    && cursor
                        .last_acknowledged
                        .is_none_or(|acknowledged| acknowledged < last.sequence)
                {
                    return Err(ClusterStoreError::InvalidAcknowledgement.into());
                }
                if cursor.reply_acknowledged {
                    return Ok(StoreMutation::AlreadyStored);
                }
                cursor.reply_acknowledged = true;
                Ok(StoreMutation::Stored)
            },
        )
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `request` (`ClusterRequestId`): Typed request submitted to a handler or transport.
    /// - `observer` (`ClusterObserverId`): Stable identity of the client observing recorded results.
    ///
    /// # Returns
    /// Type: `Effect<bool, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn detach_observer(
        &self,
        address: ClusterAddress,
        request: ClusterRequestId,
        observer: ClusterObserverId,
    ) -> Effect<bool, Self::Error> {
        self.transact(
            (address, request, observer),
            |state, (address, request, observer)| {
                let record = state
                    .records
                    .get_mut(&(address, request))
                    .ok_or(ClusterStoreError::MissingRequest)?;
                Ok(record.observers.remove(&observer))
            },
        )
    }

    ///
    /// # Parameters
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    ///
    /// # Returns
    /// Type: `Effect<usize, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn cleanup(&self, now: UtcMillis) -> Effect<usize, Self::Error> {
        self.transact(now, |state, now| {
            let before = state.records.len();
            state.records.retain(|record| !expiry(record, now));
            Ok(before - state.records.len())
        })
    }
}

impl ClusterActivationStore for MemoryClusterMessageStore {
    /// Type alias for error in cluster memory store.
    type Error = ClusterStoreError;

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    /// - `activation` (`ActivationId`): The activation supplied to this operation.
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    /// - `lease_until` (`UtcMillis`): Instant at which the claim or activation lease expires.
    ///
    /// # Returns
    /// Type: `Effect<ActivationOutcome, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn activate(
        &self,
        address: ClusterAddress,
        activation: ActivationId,
        now: UtcMillis,
        lease_until: UtcMillis,
    ) -> Effect<ActivationOutcome, Self::Error> {
        self.transact(
            (address, activation, now, lease_until),
            |state, (address, activation, now, lease_until)| {
                if lease_until <= now {
                    return Err(ClusterStoreError::LeaseNotAfterClaim);
                }
                if let Some(current) = state.current_owner.get(&address)
                    && current.phase == ActivationPhase::Active
                    && now < current.lease.lease_until
                {
                    return if current.lease.owner.activation == activation {
                        Ok(ActivationOutcome::AlreadyActive(current.lease.clone()))
                    } else {
                        Ok(ActivationOutcome::Busy(current.lease.clone()))
                    };
                }
                let generation = match state.current_owner.get(&address) {
                    None => NonZeroU64::MIN,
                    Some(current) => current
                        .lease
                        .owner
                        .generation
                        .value()
                        .get()
                        .checked_add(NonZeroU64::MIN.get())
                        .and_then(NonZeroU64::new)
                        .ok_or(ClusterStoreError::ActivationGenerationExhausted)?,
                };
                let recoverable_claims = state
                    .records
                    .iter()
                    .filter(|((candidate, _), record)| {
                        candidate == &address && matches!(&record.state, InternalState::Claimed(_))
                    })
                    .count();
                let lease = ActivationLease {
                    owner: ClusterOwner {
                        address,
                        activation,
                        generation: OwnershipGeneration::new(generation),
                    },
                    lease_until,
                };
                state.current_owner.try_insert(ActivationStatus {
                    lease: lease.clone(),
                    phase: ActivationPhase::Active,
                })?;
                Ok(ActivationOutcome::Activated {
                    lease,
                    recoverable_claims,
                })
            },
        )
    }

    ///
    /// # Parameters
    /// - `owner` (`ClusterOwner`): Worker or scope identity used to fence stale operations.
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    /// - `lease_until` (`UtcMillis`): Instant at which the claim or activation lease expires.
    ///
    /// # Returns
    /// Type: `Effect<ActivationLease, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn renew(
        &self,
        owner: ClusterOwner,
        now: UtcMillis,
        lease_until: UtcMillis,
    ) -> Effect<ActivationLease, Self::Error> {
        self.transact(
            (owner, now, lease_until),
            |state, (owner, now, lease_until)| {
                let status = state
                    .current_owner
                    .get_mut(&owner.address)
                    .ok_or(ClusterStoreError::WrongOwner)?;
                if status.phase != ActivationPhase::Active || status.lease.owner != owner {
                    return Err(ClusterStoreError::WrongOwner);
                }
                if now >= status.lease.lease_until {
                    return Err(ClusterStoreError::ActivationLeaseExpired);
                }
                if lease_until <= status.lease.lease_until {
                    return Err(ClusterStoreError::LeaseRegression);
                }
                status.lease.lease_until = lease_until;
                Ok(status.lease.clone())
            },
        )
    }

    ///
    /// # Parameters
    /// - `owner` (`ClusterOwner`): Worker or scope identity used to fence stale operations.
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    ///
    /// # Returns
    /// Type: `Effect<PassivationOutcome, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn passivate(
        &self,
        owner: ClusterOwner,
        now: UtcMillis,
    ) -> Effect<PassivationOutcome, Self::Error> {
        self.transact((owner, now), |state, (owner, now)| {
            let status = state
                .current_owner
                .get(&owner.address)
                .ok_or(ClusterStoreError::WrongOwner)?;
            if status.lease.owner != owner {
                return Err(ClusterStoreError::WrongOwner);
            }
            if status.phase == ActivationPhase::Passivated {
                return Ok(PassivationOutcome::AlreadyPassivated);
            }
            if status.phase != ActivationPhase::Active {
                return Err(ClusterStoreError::WrongOwner);
            }
            if now >= status.lease.lease_until {
                return Err(ClusterStoreError::ActivationLeaseExpired);
            }
            let outstanding = state
                .records
                .iter()
                .filter(|((address, _), record)| {
                    address == &owner.address
                        && matches!(&record.state, InternalState::Claimed(token)
                            if token.owner == owner && now < token.lease_until)
                })
                .count();
            if outstanding != 0 {
                return Ok(PassivationOutcome::OutstandingClaims { count: outstanding });
            }
            if let Some(status) = state.current_owner.get_mut(&owner.address) {
                status.phase = ActivationPhase::Passivated;
            }
            Ok(PassivationOutcome::Passivated)
        })
    }

    ///
    /// # Parameters
    /// - `owner` (`ClusterOwner`): Worker or scope identity used to fence stale operations.
    /// - `now` (`UtcMillis`): The caller-supplied current time.
    ///
    /// # Returns
    /// Type: `Effect<bool, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn abandon(&self, owner: ClusterOwner, now: UtcMillis) -> Effect<bool, Self::Error> {
        self.transact((owner, now), |state, (owner, now)| {
            let status = state
                .current_owner
                .get_mut(&owner.address)
                .ok_or(ClusterStoreError::WrongOwner)?;
            if status.lease.owner != owner {
                return Err(ClusterStoreError::WrongOwner);
            }
            if status.phase == ActivationPhase::Abandoned || now >= status.lease.lease_until {
                return Ok(false);
            }
            status.phase = ActivationPhase::Abandoned;
            Ok(true)
        })
    }

    ///
    /// # Parameters
    /// - `address` (`ClusterAddress`): Stable destination address of the entity receiving this request.
    ///
    /// # Returns
    /// Type: `Effect<Option<ActivationStatus>, Self::Error>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn inspect_activation(
        &self,
        address: ClusterAddress,
    ) -> Effect<Option<ActivationStatus>, Self::Error> {
        self.transact(address, |state, address| {
            Ok(state.current_owner.get(&address).cloned())
        })
    }
}
