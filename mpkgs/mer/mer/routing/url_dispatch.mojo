"""Pyramid URL dispatcher (`MerUrlDispatcher`) bridging `CommittedConfigurator`, Phase 0A
`asgi.AsgiRouteTable` (`effect_server::Router`), and zero-socket pure-Mojo dispatch.

- On live ASGI requests when `EXT_ASGI_ROUTE_MATCH` is present, projects the authoritative
  Axum `matched_route_id` and percent-decoded captures directly onto `MerRequest`.
- On `DummyRequest` tests (or when no `AsgiRouteTable` is mounted), evaluates compiled routes
  in exact Pyramid registration order with RFC 9110 `405 Method Not Allowed` + aggregated
  `Allow` header calculation and `HEAD`->`GET` fallback.
"""

from effect import (
    MemoryError,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiError,
    AsgiExtensions,
    AsgiRouteTable,
    CAsgiParamPair,
    read_scope_route_match,
)
from ..config import (
    ACTION_ROUTE,
    ACT_FLAG_FAST_SYNC,
    MerActionSpec,
    MerConfigSpec,
    join_route_prefix_pattern,
    resolve_conflicts,
    validate_committed_config,
)
from ..http import HttpError, MerError, MerMatchEntry, MerRequest
from .predicates import RoutePredicate
from .route_spec import (
    MerCompiledRoute,
    MerRouteMatchResult,
    match_route_pattern,
    parse_route_pattern,
)


def _static_matches_str(value: String, expected: StaticString) -> Bool:
    var vb = value.as_bytes()
    var eb = expected.as_bytes()
    if len(vb) != len(eb):
        return False
    for i in range(len(eb)):
        if vb[i] != eb[i]:
            return False
    return True


def route_not_allowed_error(res: MerRouteMatchResult) -> HttpError:
    """Build a typed RFC 9110 `405 Method Not Allowed` `HttpError` with exact `Allow` header.
    """
    return HttpError.method_not_allowed(allow=res.allow_header())


struct MerUrlDispatcher(Movable, UnsafeAuditedCapture):
    """Compiled active URL dispatch table with optional mounted Phase 0A `AsgiRouteTable`.
    """

    var routes: List[MerCompiledRoute]
    var _asgi_table: Optional[AsgiRouteTable]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerCompiledRoute.audit_capture()
        AsgiRouteTable.audit_capture()

    def __init__(
        out self,
        var routes: List[MerCompiledRoute],
        var asgi_table: Optional[AsgiRouteTable] = None,
    ):
        self.routes = routes^
        self._asgi_table = asgi_table^

    @staticmethod
    def empty() -> Self:
        return Self(List[MerCompiledRoute](), None)

    @staticmethod
    def from_routes(var routes: List[MerCompiledRoute]) -> Self:
        return Self(routes^, None)

    @staticmethod
    def from_config[
        Cfg: MerConfigSpec, E: Movable & Deinitable = NoneType
    ]() raises MerError[E] -> Self:
        """Compile all active `ACTION_ROUTE` entries from a validated `MerConfigSpec`.
        """
        validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Cfg.ActionsType]()
        var compiled = List[MerCompiledRoute]()
        var next_id = 0
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_ROUTE:
                comptime if resolved.is_active(i):
                    var full_pattern = join_route_prefix_pattern[
                        flat[i].RoutePrefixType, flat[i].Pattern
                    ]()
                    var route = parse_route_pattern[E](
                        next_id,
                        String(flat[i].RouteName),
                        full_pattern,
                        flat[i].MethodMask,
                        String(flat[i].TraverseTemplate),
                        (flat[i].Flags & ACT_FLAG_FAST_SYNC) != UInt32(0),
                    )
                    compiled.append(route^)
                    next_id += 1
        return Self(compiled^, None)

    def build_asgi_table[
        E: Movable & Deinitable = NoneType
    ](
        mut self,
        memory: PreparedMemory,
        enable_asgi_fallback: Bool = True,
    ) raises MerError[E] -> AsgiRouteTable:
        """Compile a Phase 0A `AsgiRouteTable` inside `memory` (without attaching it yet).

        Retains a handle on `self` and returns a cloned handle suitable for
        `AsgiServerMiddlewareRegistry.set_route_table(...)`.
        """
        var table: AsgiRouteTable
        try:
            table = AsgiRouteTable.create(
                memory, enable_asgi_fallback=enable_asgi_fallback
            )
        except mem_err:
            raise MerError[E].from_memory(mem_err)

        for i in range(len(self.routes)):
            try:
                self.routes[i].register_in_table(table)
            except asgi_err:
                raise MerError[E].from_asgi(asgi_err)

        var out: AsgiRouteTable
        try:
            out = table.try_clone()
        except mem_err:
            raise MerError[E].from_memory(mem_err)
        self._asgi_table = table^
        return out^

    def mount_asgi_table[
        E: Movable & Deinitable = NoneType
    ](
        mut self,
        extensions: AsgiExtensions,
        memory: PreparedMemory,
        enable_asgi_fallback: Bool = True,
    ) raises MerError[E]:
        """Compile and attach a Phase 0A `AsgiRouteTable` onto `extensions` inside `memory`.
        """
        var table = self.build_asgi_table[E](
            memory, enable_asgi_fallback=enable_asgi_fallback
        )
        try:
            table.attach_to(extensions)
        except asgi_err:
            raise MerError[E].from_asgi(asgi_err)
        _ = table^

    @staticmethod
    def mount_asgi_table_from_config[
        Cfg: MerConfigSpec, E: Movable & Deinitable = NoneType
    ](
        extensions: AsgiExtensions,
        memory: PreparedMemory,
        enable_asgi_fallback: Bool = True,
    ) raises MerError[E] -> Self:
        """Build a `MerUrlDispatcher` from `Cfg` and mount its `AsgiRouteTable` onto `extensions`.
        """
        var dispatcher = Self.from_config[Cfg, E]()
        dispatcher.mount_asgi_table[E](
            extensions, memory, enable_asgi_fallback=enable_asgi_fallback
        )
        return dispatcher^

    def add_compiled_route(mut self, var route: MerCompiledRoute):
        self.routes.append(route^)

    def set_asgi_table(mut self, var table: AsgiRouteTable):
        self._asgi_table = table^

    def has_asgi_table(self) -> Bool:
        return Bool(self._asgi_table)

    def clone_asgi_table(self) raises MemoryError -> Optional[AsgiRouteTable]:
        """Clone the shared handle to the mounted `AsgiRouteTable` (1 atomic refcount bump).
        """
        if case .some(ref tbl) = self._asgi_table:
            return tbl.try_clone()
        return None

    def build_path_via_table(
        self,
        route_id: UInt32,
        params: Span[CAsgiParamPair, _],
        alloc: RegionAllocator,
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Delegate reverse URL generation to the mounted `AsgiRouteTable` when present.
        """
        if case .some(ref tbl) = self._asgi_table:
            return tbl.build_path(route_id, params, alloc)
        return None

    def route_count(self) -> Int:
        return len(self.routes)

    def route_by_id(self, route_id: Int) -> Optional[MerCompiledRoute]:
        if (
            route_id >= 0
            and route_id < len(self.routes)
            and self.routes[route_id].route_id == route_id
        ):
            return self.routes[route_id].copy()
        for i in range(len(self.routes)):
            if self.routes[i].route_id == route_id:
                return self.routes[i].copy()
        return None

    def route_by_name(self, name: String) -> Optional[MerCompiledRoute]:
        for i in range(len(self.routes)):
            if self.routes[i].name == name:
                return self.routes[i].copy()
        return None

    def route_by_name_static(
        self, name: StaticString
    ) -> Optional[MerCompiledRoute]:
        for i in range(len(self.routes)):
            if _static_matches_str(self.routes[i].name, name):
                return self.routes[i].copy()
        return None

    def route_id_by_name(self, name: StaticString) -> Optional[UInt32]:
        for i in range(len(self.routes)):
            if _static_matches_str(self.routes[i].name, name):
                if self.routes[i].route_id >= 0:
                    return UInt32(self.routes[i].route_id)
        return None

    def route_id_by_name_str(self, name: String) -> Optional[UInt32]:
        for i in range(len(self.routes)):
            if self.routes[i].name == name:
                if self.routes[i].route_id >= 0:
                    return UInt32(self.routes[i].route_id)
        return None

    def route_name_by_id(self, route_id: UInt32) -> Optional[String]:
        var rid = Int(route_id)
        if (
            rid >= 0
            and rid < len(self.routes)
            and self.routes[rid].route_id == rid
        ):
            return self.routes[rid].name.copy()
        for i in range(len(self.routes)):
            if self.routes[i].route_id == rid:
                return self.routes[i].name.copy()
        return None

    def _lookup_route_meta(self, rid: Int) -> Tuple[String, String]:
        if (
            rid >= 0
            and rid < len(self.routes)
            and self.routes[rid].route_id == rid
        ):
            return (
                self.routes[rid].name.copy(),
                self.routes[rid].traverse_template.copy(),
            )
        for i in range(len(self.routes)):
            if self.routes[i].route_id == rid:
                return (
                    self.routes[i].name.copy(),
                    self.routes[i].traverse_template.copy(),
                )
        return (String(""), String(""))

    def _project_live_match(
        self, req: MerRequest
    ) -> Optional[MerRouteMatchResult]:
        if not req.is_live():
            return None
        guard case .some(sc) = req.scope() else:
            return None
        guard case .some(rm) = read_scope_route_match(sc) else:
            return None
        var rid = Int(rm.route_id)
        var rname, trav = self._lookup_route_meta(rid)
        var caps = List[MerMatchEntry](capacity=rm.capture_count)
        for i in range(rm.capture_count):
            if case .some(cap_view) = rm.capture_at(i):
                caps.append(
                    MerMatchEntry(
                        cap_view.name_string(), cap_view.value_string()
                    )
                )
        return MerRouteMatchResult.hit(rid, rname, caps^, trav)

    @staticmethod
    def _apply_match_to_request(mut req: MerRequest, res: MerRouteMatchResult):
        req.set_matched_route(UInt32(res.route_id), res.route_name)
        for j in range(len(res.captures)):
            req.set_matchdict_entry(res.captures[j].key, res.captures[j].value)

    def dispatch_request(self, mut req: MerRequest) -> MerRouteMatchResult:
        """Dispatch `req`, projecting Axum `EXT_ASGI_ROUTE_MATCH` when live or matching in order.
        """
        if case .some(ref tbl) = self._asgi_table:
            try:
                req.attach_route_table(tbl)
            except:
                pass

        var live_opt = self._project_live_match(req)
        if case .some(var live_res) = live_opt^:
            Self._apply_match_to_request(req, live_res)
            return live_res^

        var method = req.method()
        var path = req.path()
        var denied_allow_mask = UInt32(0)
        var saw_method_not_allowed = False

        for i in range(len(self.routes)):
            var res = match_route_pattern(self.routes[i], method, path)
            if res.matched:
                Self._apply_match_to_request(req, res)
                return res^
            if res.method_not_allowed:
                saw_method_not_allowed = True
                denied_allow_mask |= res.allow_mask

        if saw_method_not_allowed:
            return MerRouteMatchResult.method_denied(denied_allow_mask)
        return MerRouteMatchResult.no_match()

    def dispatch_request_with_predicate[
        P: RoutePredicate
    ](self, mut req: MerRequest, predicate: P) -> MerRouteMatchResult:
        """Dispatch `req` requiring `predicate.matches(req, candidate)` before accepting a route.
        """
        if case .some(ref tbl) = self._asgi_table:
            try:
                req.attach_route_table(tbl)
            except:
                pass

        var live_opt = self._project_live_match(req)
        if case .some(var live_res) = live_opt^:
            if predicate.matches(req, live_res):
                Self._apply_match_to_request(req, live_res)
                return live_res^
            return MerRouteMatchResult.no_match()

        var method = req.method()
        var path = req.path()
        var denied_allow_mask = UInt32(0)
        var saw_method_not_allowed = False

        for i in range(len(self.routes)):
            var res = match_route_pattern(self.routes[i], method, path)
            if res.matched:
                if predicate.matches(req, res):
                    Self._apply_match_to_request(req, res)
                    return res^
                continue
            if res.method_not_allowed:
                saw_method_not_allowed = True
                denied_allow_mask |= res.allow_mask

        if saw_method_not_allowed:
            return MerRouteMatchResult.method_denied(denied_allow_mask)
        return MerRouteMatchResult.no_match()


def build_asgi_route_table[
    Cfg: MerConfigSpec, E: Movable & Deinitable = NoneType
](
    memory: PreparedMemory,
    enable_asgi_fallback: Bool = True,
) raises MerError[E] -> AsgiRouteTable:
    """Compile `Cfg`'s active routes into an `AsgiRouteTable` ready for `AsgiServerMiddlewareRegistry`.
    """
    var dispatcher = MerUrlDispatcher.from_config[Cfg, E]()
    var table = dispatcher.build_asgi_table[E](
        memory, enable_asgi_fallback=enable_asgi_fallback
    )
    _ = dispatcher^
    return table^


def mount_asgi_table[
    Cfg: MerConfigSpec, E: Movable & Deinitable = NoneType
](
    extensions: AsgiExtensions,
    memory: PreparedMemory,
    enable_asgi_fallback: Bool = True,
) raises MerError[E] -> MerUrlDispatcher:
    """Compile `Cfg`'s active routes, mount a Phase 0A `AsgiRouteTable`, and return the dispatcher.
    """
    return MerUrlDispatcher.mount_asgi_table_from_config[Cfg, E](
        extensions, memory, enable_asgi_fallback=enable_asgi_fallback
    )
