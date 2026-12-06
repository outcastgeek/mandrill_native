"""Role-checked logical entity addressing and prepared message-store operations."""
from .types import (
    ClusterError,
    AcceptancePolicy,
    PositiveAttempts,
    PayloadConflictPolicy,
    MessageDisposition,
    MessageAcceptance,
    ClusterMessageStore,
    HasClusterMessageStore,
    DurableClusterMessageStore,
)
from .identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ClusterObserverId,
    ActivationId,
)
from .typed import (
    PreparedClusterStore,
    MemoryClusterMessageStore,
    OwnershipGeneration,
    ClusterAddress,
    ClusterOwner,
    ActivationLease,
    ActivationOutcome,
    MessageActivationResult,
    AcceptedRequest,
    ClaimToken,
    PreparedClusterClaim,
    PreparedClusterClaims,
    ClaimOptions,
    SavedReply,
    CompletedReply,
    accept,
    activate,
    claim,
    complete,
)
from .types import (
    ChunkSequence,
    SavedChunk,
    StoreObservation,
    StoreMutation,
    StoreCompletion,
    ReplyKind,
)
from .streaming import (
    save_chunk,
    observe,
    acknowledge_chunk,
    acknowledge_reply,
    detach_observer,
    cleanup,
)
from .activation import (
    ClusterActivationStore,
    HasClusterActivationStore,
    ActivationPhase,
    ActivationStatus,
    PassivationOutcome,
    PreparedClusterActivationCapacity,
    renew,
    passivate,
    abandon,
    inspect_activation,
)
from .executor import ClusterExecutor, HasClusterExecutor
from .entity_dispatcher import (
    EntityDispatcher,
    EntityDispatchError,
    EntityRegistrationError,
)
from .entity_proxy import ClusterClient, EntityProxy
from .client_types import ClusterClientError, ClusterPoll
from .runner import ClusterRunnerError, ClusterRunOutcome
from .prepared_client import (
    PreparedClusterClient,
    PreparedClusterClientError,
    PreparedClusterSubmission,
)
from .schedule import (
    ClusterScheduleId,
    ClusterOccurrenceId,
    ConcurrentOccurrencePolicy,
    ScheduleDisposition,
    PlannedOccurrence,
    ClusterScheduleError,
    ClusterSchedule,
)
from .singleton import ClusterSingleton, SingletonError, SingletonOutcome
from .cluster_workflow_engine import ClusterWorkflowEngine, ClusterWorkflowError
from .entity_resource import (
    EntityResource,
    EntityResourceError,
    EntityResourcePlan,
)
from .entity_definition import (
    EntityDefinition,
    EntityDefinitionError,
    ClusterDefinition,
    ClusterDefinitionError,
    ClusterEntry,
    ActivatedEntity,
    EntityActivationError,
    EntityActivationExecutor,
)
from .memory_store import (
    PreparedClusterStoreError,
    PreparedAcceptedRequest,
    PreparedClusterPayloadReservation,
    PreparedClusterObservation,
)
from .activation_table import ProviderActivationStatus
from .memory_store.snapshots import ProviderMessageScan
from .memory_store.snapshots import (
    PreparedClusterStoreCapacity,
    PreparedClusterMessageState,
    PreparedClusterSnapshot,
    PreparedClusterSnapshots,
    SavedMessage,
    MessageInspection,
)
from .prepared_runner import (
    PreparedClusterRunnerMemory,
    PreparedClusterDelivery,
    PreparedClusterClaimToken,
    PreparedClusterRunRequest,
    PreparedClusterRunnerError,
    PreparedClusterExecutor,
    run_next_prepared,
    run_next_prepared_in,
    ClusterRunner,
)
from .entity_plan import EntityPlanContext, EntityPlanBindable
from .entity_resource_native import NativeEntityPlanBodyFactory
from . import dsl
from .inspection import (
    MessageScan,
    inspect_message,
    scan_messages,
    inspect_prepared_message,
    scan_prepared_messages,
)
