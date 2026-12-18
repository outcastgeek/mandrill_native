"""Typed `AsgiServerMiddlewareRegistry` over `crates/effect_server`'s 9 `Effect<A, E, R>` stages.

Replaces ad-hoc opaque extension bags with a deterministic, typed Mojo registry
for Tier-1 Rust middleware hooks and `AsgiRouteTable` routing:
  1. `web_security` (`WebAsgiHook`: `configure_app`, `before_routing_checked`, `after_response`)
  2. `otel` (`OtelAsgiHook`: `around_selection`, `on_exit`)
  3. `identity` (`IdentityAsgiHook`: `before_environment`, `around_request`)
  4. `identity_endpoints` (`IdentityEndpointsAsgiHook`: `configure_app`, `before_environment`, `around_request`)

Enforces strict monotonic layer ordering and single-registration semantics with
zero magic numbers, zero global state, and zero opaque pointer bags.
"""

from effect import HasCancellation, MemoryError, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture
from .capabilities import (
    HasAsgiHostMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
)
from .errors import AsgiError
from .ffi import CAsgiRouteSegment, CAsgiSlice
from .router_ffi import AsgiMethod, AsgiRouteTable
from .runtime import HasTokioRuntime
from .server import AsgiServer
from .types import AsgiExtensions


# ---------------------------------------------------------------------------
# 1. Native Enums for `crates/effect_server`'s 9 Stages & Canonical Layers
# ---------------------------------------------------------------------------


enum AsgiServerStage(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """The 9 typed `Effect<A, E, R>` pipeline stages exposed by `crates/effect_server::Server`.
    """

    case configure_app
    case configure_builder
    case before_routing
    case before_routing_checked
    case after_response
    case before_environment
    case around_selection
    case around_request
    case on_exit

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .configure_app:
                return UInt8(0)
            case .configure_builder:
                return UInt8(1)
            case .before_routing:
                return UInt8(2)
            case .before_routing_checked:
                return UInt8(3)
            case .after_response:
                return UInt8(4)
            case .before_environment:
                return UInt8(5)
            case .around_selection:
                return UInt8(6)
            case .around_request:
                return UInt8(7)
            case .on_exit:
                return UInt8(8)

    @inline(.always)
    def bit_mask(self) -> UInt16:
        return UInt16(1) << UInt16(self._discriminant())

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .configure_app:
                writer.write("AsgiServerStage.configure_app")
            case .configure_builder:
                writer.write("AsgiServerStage.configure_builder")
            case .before_routing:
                writer.write("AsgiServerStage.before_routing")
            case .before_routing_checked:
                writer.write("AsgiServerStage.before_routing_checked")
            case .after_response:
                writer.write("AsgiServerStage.after_response")
            case .before_environment:
                writer.write("AsgiServerStage.before_environment")
            case .around_selection:
                writer.write("AsgiServerStage.around_selection")
            case .around_request:
                writer.write("AsgiServerStage.around_request")
            case .on_exit:
                writer.write("AsgiServerStage.on_exit")


enum AsgiMiddlewareLayer(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Canonical deterministic Tier-1 Rust middleware layers in exact pipeline order.
    """

    case web_security
    case otel
    case identity
    case identity_endpoints

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def order_rank(self) -> UInt8:
        match self:
            case .web_security:
                return UInt8(0)
            case .otel:
                return UInt8(1)
            case .identity:
                return UInt8(2)
            case .identity_endpoints:
                return UInt8(3)

    def stage_mask(self) -> UInt16:
        """Bitmask of `AsgiServerStage` hooks installed by this Tier-1 layer."""
        match self:
            case .web_security:
                return (
                    AsgiServerStage.configure_app.bit_mask()
                    | AsgiServerStage.before_routing_checked.bit_mask()
                    | AsgiServerStage.after_response.bit_mask()
                )
            case .otel:
                return (
                    AsgiServerStage.around_selection.bit_mask()
                    | AsgiServerStage.on_exit.bit_mask()
                )
            case .identity:
                return (
                    AsgiServerStage.before_environment.bit_mask()
                    | AsgiServerStage.around_request.bit_mask()
                )
            case .identity_endpoints:
                return (
                    AsgiServerStage.configure_app.bit_mask()
                    | AsgiServerStage.before_environment.bit_mask()
                    | AsgiServerStage.around_request.bit_mask()
                )

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.order_rank() == other.order_rank()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .web_security:
                writer.write("AsgiMiddlewareLayer.web_security")
            case .otel:
                writer.write("AsgiMiddlewareLayer.otel")
            case .identity:
                writer.write("AsgiMiddlewareLayer.identity")
            case .identity_endpoints:
                writer.write("AsgiMiddlewareLayer.identity_endpoints")


# ---------------------------------------------------------------------------
# 2. Typed Middleware Installer Trait
# ---------------------------------------------------------------------------


trait AsgiLayerInstaller:
    """Typed Tier-1 Rust middleware installer bound to one `AsgiMiddlewareLayer`.
    """

    comptime LAYER: AsgiMiddlewareLayer
    comptime OUTPUT: Movable & Deinitable

    def install(
        self, extensions: AsgiExtensions
    ) raises AsgiError -> Self.OUTPUT:
        ...


# ---------------------------------------------------------------------------
# 3. Typed `AsgiServerMiddlewareRegistry`
# ---------------------------------------------------------------------------


struct AsgiServerMiddlewareRegistry(Movable, UnsafeAuditedCapture):
    """Typed registry compiling Tier-1 Rust Effect middleware and `AsgiRouteTable` onto `AsgiServer`.

    Guarantees deterministic canonical installation ordering:
      `web_security` (`WebAsgiHook`)
      -> `otel` (`OtelAsgiHook`)
      -> `identity` (`IdentityAsgiHook`)
      -> `identity_endpoints` (`IdentityEndpointsAsgiHook`)

    Rejects duplicate layers, out-of-order layer registration, duplicate route tables,
    or duplicate endpoint byte-pool configuration with `AsgiError.config()`.
    All backing handles live inside consumer-supplied `PreparedMemory`.
    """

    var _control_memory: PreparedMemory
    var _extensions: AsgiExtensions
    var _route_table: Optional[AsgiRouteTable]
    var _enable_asgi_fallback: Bool
    var _has_web_security: Bool
    var _has_otel: Bool
    var _has_identity: Bool
    var _has_identity_endpoints: Bool
    var _has_demo_hook: Bool
    var _endpoint_byte_pools_enabled: Bool
    var _last_layer_rank: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var control_memory: PreparedMemory,
        var extensions: AsgiExtensions,
        enable_asgi_fallback: Bool,
    ):
        self._control_memory = control_memory^
        self._extensions = extensions^
        self._route_table = None
        self._enable_asgi_fallback = enable_asgi_fallback
        self._has_web_security = False
        self._has_otel = False
        self._has_identity = False
        self._has_identity_endpoints = False
        self._has_demo_hook = False
        self._endpoint_byte_pools_enabled = False
        self._last_layer_rank = -1

    @staticmethod
    def create(
        memory: PreparedMemory,
        enable_asgi_fallback: Bool = False,
    ) raises MemoryError -> Self:
        """Create an empty typed middleware registry backed strictly by consumer's `memory`.
        """
        var control_mem = memory.try_clone()
        var extensions = AsgiExtensions.create(control_mem)
        return Self(control_mem^, extensions^, enable_asgi_fallback)

    def _validate_layer_order(
        self, layer: AsgiMiddlewareLayer
    ) raises AsgiError:
        if self.has_layer(layer):
            raise AsgiError.config()
        var rank = Int(layer.order_rank())
        if rank < self._last_layer_rank:
            raise AsgiError.config()

    def _mark_layer_installed(mut self, layer: AsgiMiddlewareLayer):
        match layer:
            case .web_security:
                self._has_web_security = True
            case .otel:
                self._has_otel = True
            case .identity:
                self._has_identity = True
            case .identity_endpoints:
                self._has_identity_endpoints = True
        self._last_layer_rank = Int(layer.order_rank())

    def _ensure_route_table(mut self) raises AsgiError:
        if not self._route_table:
            try:
                self._route_table = AsgiRouteTable.create(
                    self._control_memory,
                    enable_asgi_fallback=self._enable_asgi_fallback,
                )
            except err:
                raise AsgiError.from_memory(err)

    def register[
        I: AsgiLayerInstaller,
    ](mut self, installer: I) raises AsgiError -> I.OUTPUT:
        """Install a typed `AsgiLayerInstaller` in deterministic canonical stage order.
        """
        self._validate_layer_order(I.LAYER)
        var out = installer.install(self._extensions)
        self._mark_layer_installed(I.LAYER)
        return out^

    def add_web_security[
        Out: Movable & Deinitable,
        F: def(AsgiExtensions) raises AsgiError -> Out,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install the `WebAsgiHook` layer (`configure_app`, `before_routing_checked`, `after_response`).
        """
        self._validate_layer_order(AsgiMiddlewareLayer.web_security)
        var out = installer(self._extensions)
        self._mark_layer_installed(AsgiMiddlewareLayer.web_security)
        return out^

    def add_web_security_mapped[
        Out: Movable & Deinitable,
        Err: Movable & Deinitable,
        F: def(AsgiExtensions) raises Err -> Out,
        map_err: def(var Err) thin -> AsgiError,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install `WebAsgiHook` mapping a sibling bridge error (e.g., `WebError`) into `AsgiError`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.web_security)
        var out: Out
        try:
            out = installer(self._extensions)
        except err:
            raise map_err(err^)
        self._mark_layer_installed(AsgiMiddlewareLayer.web_security)
        return out^

    def add_otel[
        Out: Movable & Deinitable,
        F: def(AsgiExtensions) raises AsgiError -> Out,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install the `OtelAsgiHook` layer (`around_selection`, `on_exit`) after `web_security`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.otel)
        var out = installer(self._extensions)
        self._mark_layer_installed(AsgiMiddlewareLayer.otel)
        return out^

    def add_otel_mapped[
        Out: Movable & Deinitable,
        Err: Movable & Deinitable,
        F: def(AsgiExtensions) raises Err -> Out,
        map_err: def(var Err) thin -> AsgiError,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install `OtelAsgiHook` mapping a sibling bridge error (e.g., `OtelError`) into `AsgiError`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.otel)
        var out: Out
        try:
            out = installer(self._extensions)
        except err:
            raise map_err(err^)
        self._mark_layer_installed(AsgiMiddlewareLayer.otel)
        return out^

    def add_identity[
        Out: Movable & Deinitable,
        F: def(AsgiExtensions) raises AsgiError -> Out,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install the `IdentityAsgiHook` layer (`before_environment`, `around_request`) after `otel`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.identity)
        var out = installer(self._extensions)
        self._mark_layer_installed(AsgiMiddlewareLayer.identity)
        return out^

    def add_identity_mapped[
        Out: Movable & Deinitable,
        Err: Movable & Deinitable,
        F: def(AsgiExtensions) raises Err -> Out,
        map_err: def(var Err) thin -> AsgiError,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install `IdentityAsgiHook` mapping a sibling bridge error (e.g., `IdentityError`) into `AsgiError`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.identity)
        var out: Out
        try:
            out = installer(self._extensions)
        except err:
            raise map_err(err^)
        self._mark_layer_installed(AsgiMiddlewareLayer.identity)
        return out^

    def add_identity_endpoints[
        Out: Movable & Deinitable,
        F: def(AsgiExtensions) raises AsgiError -> Out,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install the `IdentityEndpointsAsgiHook` D19 endpoint mount layer after `identity`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.identity_endpoints)
        var out = installer(self._extensions)
        self._mark_layer_installed(AsgiMiddlewareLayer.identity_endpoints)
        return out^

    def add_identity_endpoints_mapped[
        Out: Movable & Deinitable,
        Err: Movable & Deinitable,
        F: def(AsgiExtensions) raises Err -> Out,
        map_err: def(var Err) thin -> AsgiError,
    ](mut self, installer: F) raises AsgiError -> Out:
        """Install `IdentityEndpointsAsgiHook` mapping `IdentityError` into `AsgiError`.
        """
        self._validate_layer_order(AsgiMiddlewareLayer.identity_endpoints)
        var out: Out
        try:
            out = installer(self._extensions)
        except err:
            raise map_err(err^)
        self._mark_layer_installed(AsgiMiddlewareLayer.identity_endpoints)
        return out^

    def add_route(
        mut self,
        route_id: UInt32,
        method_mask: UInt32,
        segments: Span[CAsgiRouteSegment, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route onto this registry's owned `AsgiRouteTable`.
        """
        self._ensure_route_table()
        if case .some(ref table) = self._route_table:
            table.add_route(
                route_id,
                method_mask,
                segments,
                name=name,
                authorization=authorization,
                allow_anonymous=allow_anonymous,
            )

    def add_method_route(
        mut self,
        route_id: UInt32,
        method: AsgiMethod,
        segments: Span[CAsgiRouteSegment, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route for one `AsgiMethod`."""
        self.add_route(
            route_id,
            method.bit_mask(),
            segments,
            name=name,
            authorization=authorization,
            allow_anonymous=allow_anonymous,
        )

    def add_route_with_custom_methods(
        mut self,
        route_id: UInt32,
        method_mask: UInt32,
        segments: Span[CAsgiRouteSegment, _],
        custom_methods: Span[CAsgiSlice, _],
        name: StaticString = "",
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Compile and register a typed route accepting custom HTTP methods alongside standard bits.
        """
        self._ensure_route_table()
        if case .some(ref table) = self._route_table:
            table.add_route_with_custom_methods(
                route_id,
                method_mask,
                segments,
                custom_methods,
                name=name,
                authorization=authorization,
                allow_anonymous=allow_anonymous,
            )

    def set_route_table(
        mut self, var table: AsgiRouteTable
    ) raises AsgiError:
        """Attach a pre-built `AsgiRouteTable`; fails with `AsgiError.config()` if already set.
        """
        if self._route_table:
            raise AsgiError.config()
        self._route_table = table^

    def route_table(self) raises MemoryError -> Optional[AsgiRouteTable]:
        """Clone a handle to the registry's `AsgiRouteTable` for runtime reverse URL building.
        """
        if case .some(ref table) = self._route_table:
            return table.try_clone()
        return None

    def route_count(self) -> Int:
        if case .some(ref table) = self._route_table:
            return table.count()
        return 0

    def enable_endpoint_byte_pools(
        mut self,
        encoded_buffers: Int,
        encoded_bytes: Int,
        decoded_buffers: Int,
        decoded_bytes: Int,
        output_buffers: Int,
        output_bytes: Int,
        response_header_buffers: Int,
        response_header_bytes: Int,
    ) raises AsgiError:
        """Configure `PreparedEndpointBytePools` inside `REGION_BODIES`; rejects duplicate configuration.
        """
        if self._endpoint_byte_pools_enabled:
            raise AsgiError.config()
        self._extensions.enable_endpoint_byte_pools(
            encoded_buffers,
            encoded_bytes,
            decoded_buffers,
            decoded_bytes,
            output_buffers,
            output_bytes,
            response_header_buffers,
            response_header_bytes,
        )
        self._endpoint_byte_pools_enabled = True

    def add_demo_header_tag(
        mut self,
        extension_id: UInt64,
        header_name: StaticString,
        static_tag: StaticString,
    ):
        """Attach the built-in `after_response` + scope-tag extension hook."""
        self._extensions.add_demo_header_tag(
            extension_id, header_name, static_tag
        )
        self._has_demo_hook = True

    def has_layer(self, layer: AsgiMiddlewareLayer) -> Bool:
        match layer:
            case .web_security:
                return self._has_web_security
            case .otel:
                return self._has_otel
            case .identity:
                return self._has_identity
            case .identity_endpoints:
                return self._has_identity_endpoints

    def has_web_security(self) -> Bool:
        return self._has_web_security

    def has_otel(self) -> Bool:
        return self._has_otel

    def has_identity(self) -> Bool:
        return self._has_identity

    def has_identity_endpoints(self) -> Bool:
        return self._has_identity_endpoints

    def has_route_table(self) -> Bool:
        return Bool(self._route_table)

    def has_endpoint_byte_pools(self) -> Bool:
        return self._endpoint_byte_pools_enabled

    def active_stage_mask(self) -> UInt16:
        """Bitmask of `crates/effect_server::Server` stages populated by this registry.
        """
        var mask = UInt16(0)
        if self._has_web_security:
            mask |= AsgiMiddlewareLayer.web_security.stage_mask()
        if self._has_otel:
            mask |= AsgiMiddlewareLayer.otel.stage_mask()
        if self._has_identity:
            mask |= AsgiMiddlewareLayer.identity.stage_mask()
        if self._has_identity_endpoints:
            mask |= AsgiMiddlewareLayer.identity_endpoints.stage_mask()
        if self._route_table:
            mask |= (
                AsgiServerStage.configure_app.bit_mask()
                | AsgiServerStage.before_environment.bit_mask()
            )
        if self._has_demo_hook:
            mask |= AsgiServerStage.after_response.bit_mask()
        return mask

    def has_stage(self, stage: AsgiServerStage) -> Bool:
        return (self.active_stage_mask() & stage.bit_mask()) != UInt16(0)

    def into_extensions(deinit self) raises AsgiError -> AsgiExtensions:
        """Finalize this registry, mount any registered `AsgiRouteTable`, and yield `AsgiExtensions`.
        """
        if case .some(var table) = self._route_table^:
            table.attach_to(self._extensions)
            _ = table^
        return self._extensions^

    def attach_to[
        E: Movable & Deinitable,
        R: HasCancellation
        & HasTokioRuntime
        & HasAsgiHostMemory
        & HasAsgiRequest
        & HasAsgiRequestBinding
        & Deinitable,
    ](
        deinit self, var server: AsgiServer[E, R]
    ) raises AsgiError -> AsgiServer[E, R]:
        """Finalize this registry and attach the compiled Rust middleware pipeline to `server`.
        """
        var exts = self^.into_extensions()
        return server^.with_extensions(exts^)
