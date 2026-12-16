"""Optional D19 `IdentityEndpoints` / `EndpointGroup` mounting seam & exact `PreparedWorkflowGroup::frame_demand` accounting.

Maps all 10 `crates/effect_server_identity::endpoints::EndpointGroup` semantic groups
(`Registration`, `Login`, `Recovery`, `Authenticator`, `Passkeys`, `External`, `Management`,
`Logout`, `Refresh`, `Antiforgery`) under a consumer-selected `route_prefix` (e.g. `"/auth"`),
strictly funded from consumer's pre-allocated `Region` budget in `R` with zero magic defaults.
"""

from std.ffi import c_size_t
from asgi import AsgiExtensions
from effect import PreparedMemory, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from .errors import IdentityError
from .ffi import (
    CIdentityAllocatorVTable,
    CIdentityEndpointBudget,
    CIdentityEndpointConfig,
    CIdentityEndpointDemand,
    CIdentitySlice,
    ENDPOINT_GROUP_ALL,
    ENDPOINT_GROUP_ANTIFORGERY,
    ENDPOINT_GROUP_AUTHENTICATOR,
    ENDPOINT_GROUP_EXTERNAL,
    ENDPOINT_GROUP_LOGIN,
    ENDPOINT_GROUP_LOGOUT,
    ENDPOINT_GROUP_MANAGEMENT,
    ENDPOINT_GROUP_PASSKEYS,
    ENDPOINT_GROUP_RECOVERY,
    ENDPOINT_GROUP_REFRESH,
    ENDPOINT_GROUP_REGISTRATION,
    IDENTITY_OK,
    ffi_identity_endpoints_create,
    ffi_identity_endpoints_destroy,
    ffi_identity_endpoints_install_asgi_hook,
    ffi_identity_endpoints_route_count,
    ffi_identity_query_endpoint_demand,
)
from .handle import IdentityHandle
from .memory import export_identity_region_allocator


struct IdentityEndpointConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Explicit consumer-supplied configuration for mounting D19 `IdentityEndpoints` semantic groups.

    Every parameter is explicit (zero hidden body-limit or concurrency defaults):
    - `route_prefix`: validated literal prefix (e.g. `"/auth"` or `"/"`)
    - `enabled_groups`: non-empty bitmask of `ENDPOINT_GROUP_*` flags
    - `max_body_bytes`: explicit maximum request-body byte ceiling (`> 0`)
    - `concurrent_requests`: explicit concurrent mounted-endpoint request budget (`> 0`)
    """

    var route_prefix: String
    var enabled_groups: UInt32
    var max_body_bytes: Int
    var concurrent_requests: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var route_prefix: String,
        enabled_groups: UInt32,
        max_body_bytes: Int,
        concurrent_requests: UInt32,
    ):
        self.route_prefix = route_prefix^
        self.enabled_groups = enabled_groups
        self.max_body_bytes = max_body_bytes
        self.concurrent_requests = concurrent_requests

    def __init__(out self, *, copy: Self):
        self.route_prefix = copy.route_prefix.copy()
        self.enabled_groups = copy.enabled_groups
        self.max_body_bytes = copy.max_body_bytes
        self.concurrent_requests = copy.concurrent_requests


@fieldwise_init
struct IdentityEndpointBudget(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-chosen physical byte budget for a dedicated D19 `IdentityEndpoints` mount.
    """

    var total_bytes: Int
    var alignment: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct IdentityEndpointDemand(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Exact upfront demand derived from `PreparedWorkflowGroup::frame_demand`,
    `IdentityDefinition::authorization_stage_demand`, and `IdentityDefinition::cookie_stage_demand`.
    """

    var required_alignment: Int
    var min_total_bytes: Int
    var mounted_route_count: Int
    var recipe_frame_count: Int
    var recipe_frame_bytes: Int
    var recipe_frame_align: Int
    var work_frame_count: Int
    var work_frame_bytes: Int
    var work_frame_align: Int
    var cleanup_frame_count: Int
    var cleanup_frame_bytes: Int
    var cleanup_frame_align: Int
    var detached_cancellations: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_budget(
        self, extra_headroom_bytes: Int = 0
    ) raises IdentityError -> IdentityEndpointBudget:
        """Build a consumer-chosen `IdentityEndpointBudget` from exact floors + explicit headroom.
        """
        if extra_headroom_bytes < 0:
            raise IdentityError.configuration()
        return IdentityEndpointBudget(
            self.min_total_bytes + extra_headroom_bytes,
            self.required_alignment,
        )


def query_identity_endpoint_demand(
    config: IdentityEndpointConfig,
) raises IdentityError -> IdentityEndpointDemand:
    """Query exact checked Rust D19 `IdentityEndpoints` demand (`effect_identity_query_endpoint_demand`).

    Refuses invalid prefixes, empty/unknown `ENDPOINT_GROUP_*` flags, or zero bounds with a typed
    `IdentityError` without silent clamping.
    """
    if config.max_body_bytes <= 0 or config.concurrent_requests == UInt32(0):
        raise IdentityError.configuration()
    var raw_cfg = CIdentityEndpointConfig(
        CIdentitySlice.from_span(config.route_prefix.as_bytes()),
        c_size_t(config.max_body_bytes),
        config.enabled_groups,
        config.concurrent_requests,
    )
    var raw = CIdentityEndpointDemand.zeroed()
    var st = ffi_identity_query_endpoint_demand(raw_cfg, raw)
    if st != IDENTITY_OK:
        raise IdentityError.from_status(st)
    return IdentityEndpointDemand(
        Int(raw.required_alignment),
        Int(raw.min_total_bytes),
        Int(raw.mounted_route_count),
        Int(raw.recipe_frame_count),
        Int(raw.recipe_frame_bytes),
        Int(raw.recipe_frame_align),
        Int(raw.work_frame_count),
        Int(raw.work_frame_bytes),
        Int(raw.work_frame_align),
        Int(raw.cleanup_frame_count),
        Int(raw.cleanup_frame_bytes),
        Int(raw.cleanup_frame_align),
        Int(raw.detached_cancellations),
    )


struct IdentityEndpointsMount(Movable, UnsafeAuditedCapture):
    """RAII regional owner of mounted D19 `IdentityEndpoints` routes.

    Retain this handle until AFTER the ASGI host stops and drains; `__deinit__` releases
    100% of `REGION_ID_ENDPOINTS` bytes back to the consumer's `RegionAllocator` with zero leaks.
    """

    var _handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, _handle: c_size_t):
        self._handle = _handle

    def __init__(out self, *, deinit move: Self):
        self._handle = move._handle

    def __deinit__(deinit self):
        if self._handle != c_size_t(0):
            ffi_identity_endpoints_destroy(self._handle)

    @staticmethod
    def create[
        Caps: UInt32, Policies: UInt32
    ](
        identity: IdentityHandle[Caps, Policies],
        segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        config: IdentityEndpointConfig,
        budget: IdentityEndpointBudget,
    ) raises IdentityError -> Self:
        """Assemble selected D19 `EndpointGroup`s inside consumer's regional `segment_allocator`.
        """
        if (
            config.max_body_bytes <= 0
            or config.concurrent_requests == UInt32(0)
            or budget.total_bytes <= 0
            or budget.alignment <= 0
        ):
            raise IdentityError.configuration()
        var vt: CIdentityAllocatorVTable
        try:
            vt = export_identity_region_allocator(
                segment_allocator, control_memory
            )
        except err:
            raise IdentityError.from_memory(err)
        var raw_cfg = CIdentityEndpointConfig(
            CIdentitySlice.from_span(config.route_prefix.as_bytes()),
            c_size_t(config.max_body_bytes),
            config.enabled_groups,
            config.concurrent_requests,
        )
        var raw_bud = CIdentityEndpointBudget(
            c_size_t(budget.total_bytes),
            c_size_t(budget.alignment),
        )
        var out_st = IDENTITY_OK
        var raw = ffi_identity_endpoints_create(
            identity.raw_handle(), vt, raw_cfg, raw_bud, out_st
        )
        if out_st != IDENTITY_OK or raw == c_size_t(0):
            raise IdentityError.from_status(out_st)
        return Self(raw)

    def install(self, extensions: AsgiExtensions) raises IdentityError:
        """Mount the assembled D19 `IdentityEndpoints` router onto `AsgiExtensions`.
        """
        if self._handle == c_size_t(0):
            raise IdentityError.invalid()
        var st = ffi_identity_endpoints_install_asgi_hook(
            self._handle, extensions.raw_handle()
        )
        if st != IDENTITY_OK:
            raise IdentityError.from_status(st)

    def route_count(self) -> Int:
        """Return the exact number of mounted D19 HTTP routes."""
        if self._handle == c_size_t(0):
            return 0
        return Int(ffi_identity_endpoints_route_count(self._handle))

    def raw_handle(self) -> c_size_t:
        """Return the raw opaque `IdentityEndpointsHandle*` address."""
        return self._handle


def install_identity_endpoints[
    Caps: UInt32, Policies: UInt32
](
    identity: IdentityHandle[Caps, Policies],
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
    extensions: AsgiExtensions,
    config: IdentityEndpointConfig,
    budget: IdentityEndpointBudget,
) raises IdentityError -> IdentityEndpointsMount:
    """Create and mount D19 `IdentityEndpoints` onto `AsgiExtensions`, returning its RAII handle.
    """
    var mount = IdentityEndpointsMount.create(
        identity, segment_allocator, control_memory, config, budget
    )
    mount.install(extensions)
    return mount^
