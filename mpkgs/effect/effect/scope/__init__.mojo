"""Service composition and scoped resource ownership."""

from .owner import (
    EscapingResourceOwner,
    HasScope,
    ResourceOwner,
    ResourceView,
    ScopeFinalization,
    ScopeOwner,
    ScopedFiber,
    ScopedOperation,
    finish_cleanup,
    retain_cleanup_failure,
)

from .owner import OwnedFiber
from .registration import register_release, register_shared_release
from .layer import (
    Layer,
    provide_layer,
    provide_some,
    service,
    layer_from_effect,
    layer_from_factory,
    scoped_layer,
    build_layer_effect,
    provide_layer_execution_layout,
    provide_some_execution_layout,
    layer_factory_execution_layout,
    build_layer_execution_layout,
    layer_merge_execution_layout,
    layer_provide_execution_layout,
)
from .owner import ResourceValue
from .shared import (
    SharedScope,
    ScopeCloseStatus,
    SharedRegistration,
    ScopeEntryPromise,
    ScopeClosedWait,
    ScopeCloseOperation,
    await_closed,
    close_scope,
    closed_wait_execution_layout,
    close_scope_execution_layout,
)
from .acquisition import (
    HasSharedScope,
    acquire_resource,
    acquire_effect,
    acquire_effect_in_scope,
)
from .scoped import scoped
from .finalization import ensuring_with
from .resource import (
    ResourceBinding,
    ResourceAdmission,
    resource_binding_execution_layout,
    resource_admission_execution_layout,
    resource_access,
)
from .layout import (
    ensuring_execution_layout,
    scope_execution_layout,
    resource_execution_layout,
    pending_resource_execution_layout,
    standalone_execution_layout,
    standalone_pending_execution_layout,
    effect_acquisition_execution_layout,
)
from .parity import (
    Scope,
    PreparedScope,
    ScopePermit,
    PreparedScopePermit,
    PreparedScopeClose,
    PreparedCloseWait,
    PreparedScopeCloseDemand,
    PreparedScopeAdmissionError,
    PreparedScopeTargetMismatch,
    TargetMismatch,
    Release,
    PreparedRelease,
    PreparedReleasePlan,
    PreparedCheckpoint,
    PreparedResourceBinding,
    PreparedResourceDemand,
    PreparedResourcePlan,
    PreparedResourceValue,
    PreparedFutureResourceBinding,
    PreparedFutureResourcePlan,
    PreparedGraphResourceValue,
    AdmittedScopedAcquisition,
    ScopedBody,
    Fiber,
)
