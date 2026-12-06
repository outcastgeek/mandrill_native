//! Logical entity execution and recoverable message delivery.
//!
//! An addressed request is accepted by a message store before a runner claims
//! and executes it. Ownership generations and claim leases fence stale workers;
//! replies are recorded before delivery. The store is the authority for those
//! decisions. In-memory providers preserve the logical rules only while the
//! process lives. `ClusterWorkflowEngine` connects addressed delivery to an
//! independent workflow engine, without becoming a second workflow journal.

/// Activation ownership transitions and fencing.
mod activation;
/// Shared activation index for the volatile store's message and owner fences.
mod activation_table;
/// Typed submission and observation of Cluster requests.
mod client;
/// Workflow control through typed Cluster messages.
mod cluster_workflow_engine;
/// Typed entity registration and dispatch.
mod entity;
/// Derivation of entity-addressed RPC operations.
mod entity_proxy;
/// Resources owned by one entity activation.
mod entity_resource;
/// Volatile in-memory Cluster message storage.
mod memory_store;
/// Atomic acceptance, claims, replies, and acknowledgement contracts.
mod message_store;
/// Prepared typed submission and observation over the existing store contract.
mod prepared_client;
/// Selected native delivery through the existing Cluster fencing contract.
mod prepared_runner;
/// Claiming and executing accepted Cluster messages.
mod runner;
/// Logical recurring entity execution.
mod schedule;
/// Ownership of one logical singleton execution.
mod singleton;
/// Stable Cluster identities and delivery policies.
mod types;

pub use activation::{
    ActivationLease, ActivationOutcome, ActivationPhase, ActivationStatus, ClusterActivationStore,
    HasClusterActivationStore, PassivationOutcome,
};
pub use activation_table::PreparedClusterActivationCapacity;
pub use client::{ClusterClient, ClusterClientError, ClusterPoll};
pub use cluster_workflow_engine::{ClusterWorkflowEngine, ClusterWorkflowError};
pub use entity::{
    ClusterExecutor, EntityDispatchError, EntityDispatcher, EntityRegistrationError,
    HasClusterExecutor,
};
pub use entity_proxy::EntityProxy;
pub use entity_resource::{EntityResource, EntityResourceError};
pub use memory_store::{
    MemoryClusterMessageStore, PreparedAcceptedRequest, PreparedClusterChunk, PreparedClusterClaim,
    PreparedClusterClaims, PreparedClusterMessageState, PreparedClusterObservation,
    PreparedClusterPayloadReservation, PreparedClusterReply, PreparedClusterSnapshot,
    PreparedClusterSnapshots, PreparedClusterStoreCapacity, PreparedClusterStoreError,
};
pub use message_store::{
    AcceptancePolicy, AcceptedRequest, ClaimOptions, ClaimToken, ClusterMessageStore,
    ClusterStoreError, ClusterStoreOperation, CompletedReply, DurableClusterMessageStore,
    HasClusterMessageStore, MessageAcceptance, MessageDisposition, MessageInspection, MessageScan,
    MessageStoreCapacity, ObserverCursor, PayloadConflictPolicy, ReplyKind, SavedChunk,
    SavedMessage, SavedMessageState, SavedReply, StoreCompletion, StoreMutation, StoreObservation,
};
pub use prepared_client::{
    PreparedClusterClient, PreparedClusterClientError, PreparedClusterSubmission,
};
pub use prepared_runner::{
    PreparedClusterClaimToken, PreparedClusterDelivery, PreparedClusterExecutor,
    PreparedClusterRunRequest, PreparedClusterRunnerError, PreparedClusterRunnerMemory,
};
pub use runner::{ClusterRunOutcome, ClusterRunner, ClusterRunnerError};
pub use schedule::{
    ClusterOccurrenceId, ClusterSchedule, ClusterScheduleError, ClusterScheduleId,
    ConcurrentOccurrencePolicy, PlannedOccurrence, ScheduleDisposition,
};
pub use singleton::{ClusterSingleton, SingletonError, SingletonOutcome};
pub use types::{
    ActivationId, ClusterAddress, ClusterEntityId, ClusterEntityType, ClusterIdentityError,
    ClusterObserverId, ClusterOwner, ClusterRequestId, ClusterShardId, OwnershipGeneration,
};

pub use entity_resource::EntityResourcePlan;
#[doc(hidden)]
pub use entity_resource::{EntityPlanBindable, EntityPlanContext};

/// Resource-aware typed definitions and checked activation catalogs.
mod entity_definition;
pub use entity_definition::{
    ClusterDefinition, ClusterDefinitionError, ClusterEntry, EntityDefinition,
    EntityDefinitionError,
};

pub use entity_definition::{ActivatedEntity, EntityActivationEffect, EntityActivationError};
