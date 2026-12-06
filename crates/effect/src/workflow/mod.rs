//! Typed workflow definitions and engine capabilities.
//!
//! A definition's stable identity, version, and compatibility signature name
//! recorded execution history. [`Durable`] coordinates replayable steps;
//! ordinary Effect work belongs in named activities. The workflow engine is an
//! `R` capability and need not use Cluster. A memory engine can reconstruct
//! supplied snapshots but does not guarantee crash recovery. Where physical
//! durability matters, provider marker traits express the required warranty.
//! Supply [`HasWorkflowEngine`] in `R` and pass a stable [`WorkflowRunId`] to
//! [`WorkflowDefinition::execute`]. [`WorkflowRunResult`] preserves the domain
//! outcome and run state. `queue_coffee_orders` shows a queued workflow signal.

/// Typed activity definitions and execution.
mod activity;
/// Recorded compensation identities and outcomes.
mod compensation;
/// Durable workflow operation binding.
mod durable;
/// Parent-child workflow identities and propagation.
mod durable_child;
/// Named recoverable workflow deadlines.
mod durable_clock;
/// Typed durable signals and completion tokens.
mod durable_deferred;
/// Recorded bounded parallelism and races.
mod durable_parallel;
/// Persisted-queue handoff to workflow completion.
mod durable_queue;
/// Stable encodings of workflow identities and records.
mod encoding;
#[path = "workflow.rs"]
mod execution;
/// Independent in-memory execution and replay.
mod memory_workflow_engine;
/// Workflow engine control and storage contracts.
mod workflow_engine;
/// Typed workflow control protocol derivation.
mod workflow_proxy;
/// Execution identities, states, and typed outcomes.
mod workflow_types;

pub use activity::{ActivityRunError, TypedWorkflowActivity, WorkflowActivity, WorkflowCodecError};
pub use compensation::{CompensatedFailure, CompensationRunError, WorkflowCompensation};
pub use durable::{Durable, activity as durable_activity};
pub use durable_child::{DurableChild, DurableChildError};
pub use durable_clock::{DurableClock, DurableClockEffect, DurableClockError};
pub use durable_deferred::{DurableDeferred, DurableSignalError, DurableSignalWait};
pub use durable_parallel::{
    DurableBranch, DurableParallel, DurableParallelError, DurableRace, DurableRaceError,
    DurableRetry, DurableRetryError, DurableRetryPolicy,
};
pub use durable_queue::{
    DurableQueue, DurableQueueEffect, DurableQueueError, DurableQueueWorkerEffect,
    DurableQueueWorkerError, DurableRequiredQueue,
};
pub use execution::{TypedWorkflowDefinition, WorkflowRunError, WorkflowRunResult, WorkflowStep};
pub use memory_workflow_engine::{
    MemoryWorkflowEngine, PreparedMemoryWorkflowEngine, PreparedWorkflowCapacity,
    PreparedWorkflowError, PreparedWorkflowHistoryCursor, PreparedWorkflowHistoryError,
    PreparedWorkflowHistoryPage, WorkflowHistoryRecord, WorkflowMigration, WorkflowReplayPolicy,
    WorkflowShutdownPolicy, WorkflowShutdownReport,
};
pub use workflow_engine::{
    CancellationOutcome, ChildWait, DeadlineClear, DeadlineWait, DeadlineWake,
    DurableWorkflowEngine, HasWorkflowEngine, SignalWait, WorkflowEngine, WorkflowEngineError,
};
pub use workflow_proxy::{
    HasWorkflowReplyStorage, WorkflowCommand, WorkflowProxy, WorkflowProxyError, WorkflowReply,
    WorkflowSnapshotReply,
};
pub use workflow_types::{
    CompensationState, EncodedWorkflowOutcome, RecordedActivity, RecordedChild,
    RecordedCompensation, RecordedDeadline, RecordedRace, RecordedSignal, WorkflowActivityId,
    WorkflowCompensationId, WorkflowDeadlineId, WorkflowDefinition, WorkflowDefinitionId,
    WorkflowHandle, WorkflowHead, WorkflowIdentityError, WorkflowOutcomeKind, WorkflowRaceId,
    WorkflowRegistration, WorkflowRunId, WorkflowSignalId, WorkflowSnapshot, WorkflowStatus,
    WorkflowVersion, WorkflowWait, WorkflowWakeReason,
};

pub use workflow_types::WorkflowCheckpoint;

#[doc(hidden)]
pub use durable::DurableContext;
