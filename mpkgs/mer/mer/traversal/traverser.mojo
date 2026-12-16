"""Pyramid `ResourceTreeTraverser` (synchronous & effectful async traversal) for `@mpkgs/mer`
(`mer.traversal.traverser`).

Implements exact Pyramid `2.2.dev0` traversal rules:
- `@@view` view selector: strips `@@`, sets `view_name`, captures remaining segments in `subpath`,
  and halts traversal immediately (even if a child with that name exists).
- Missing child (`None`): sets `view_name` to the current segment, captures remaining segments in
  `subpath`, and halts traversal.
- Full resolution: `view_name = ""`, `subpath = []`.
- Virtual Host Monster (`X-VHM-Root` / `vhm_root`): prepends virtual-root segments, tracks
  `virtual_root` and `virtual_root_path`, and accumulates exact `traversed` segments from root
  to `context`.
- Iterative `Effect` execution via `effect.core.iteration.iterate_with_storage` (O(1) stack and
  O(1) active child frames, supporting async SQL/Cache/Identity lookups inside `traverse_child`,
  zero `MutUntrackedOrigin` pointer escapes).
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.iteration import iterate_with_storage
from ..http import MerError, MerRequest
from ..http.response import _mer_on_memory
from .lineage import split_traversal_path
from .resource import (
    AclProvider,
    EffectTraversable,
    Locatable,
    MerAclAce,
    MerResourceRecord,
    SyncTraversable,
    _acl_chain_copy,
)


# ---------------------------------------------------------------------------
# Authoritative Pyramid Traversal Constants
# ---------------------------------------------------------------------------

# Pyramid `ResourceTreeTraverser.VIEW_SELECTOR` prefix forcing explicit view selection.
comptime VIEW_SELECTOR: StaticString = StaticString("@@")

# Pyramid Virtual Host Monster header (`HTTP_X_VHM_ROOT`).
comptime VH_ROOT_HEADER: StaticString = StaticString("x-vhm-root")


# ---------------------------------------------------------------------------
# Internal Helpers (Segment Slicing, `@@` Selector, VHM Formatting, Request Clone)
# ---------------------------------------------------------------------------


def _is_view_selector(segment: String) -> Bool:
    var b = segment.as_bytes()
    return len(b) >= 2 and b[0] == UInt8(ord("@")) and b[1] == UInt8(ord("@"))


def _strip_view_selector(segment: String) -> String:
    var b = segment.as_bytes()
    if len(b) <= 2:
        return String("")
    return String(StringSpan(unsafe_from_utf8=b[2 : len(b)]))


def _slice_strings(items: List[String], start: Int) -> List[String]:
    var out = List[String]()
    var n = len(items)
    if start >= n:
        return out^
    var from_idx = start if start >= 0 else 0
    for i in range(from_idx, n):
        out.append(items[i].copy())
    return out^


def _concat_segments(a: List[String], b: List[String]) -> List[String]:
    var out = List[String]()
    for i in range(len(a)):
        out.append(a[i].copy())
    for i in range(len(b)):
        out.append(b[i].copy())
    return out^


def format_virtual_root_path(virtual_root_path: List[String]) -> String:
    """Format a virtual-root segment list as `""` (no VHM) or `"/seg1/seg2"`."""
    var n = len(virtual_root_path)
    if n == 0:
        return String("")
    var out = String("")
    for i in range(n):
        out += "/"
        out += virtual_root_path[i]
    return out^


def _clone_request_for_traversal[
    R: HasMemory & Deinitable
](req: MerRequest[R]) raises MemoryError -> MerRequest[R]:
    """Create an owned `MerRequest[R]` backed by `req`'s regional `PreparedMemory` and
    `RegionAllocator` so effectful traversal runs with zero borrowed stack pointers.
    """
    var cloned: MerRequest[R]
    if req.is_live():
        var maybe_scope = req.scope()
        var maybe_conn = req.connection()
        guard case .some(sc) = maybe_scope else:
            raise MemoryError(MemoryError.InvalidLayout)
        guard case .some(cn) = maybe_conn else:
            raise MemoryError(MemoryError.InvalidLayout)
        cloned = MerRequest[R].from_asgi(
            sc,
            cn,
            req.construction_memory(),
            req.payload_allocator(),
            max_render_bytes=req.max_render_bytes,
            max_problem_bytes=req.max_problem_bytes,
        )
    else:
        cloned = MerRequest[R].dummy(
            req.method(),
            req.path(),
            req.construction_memory(),
            req.payload_allocator(),
            query_string=req.query_string(),
            scheme=req.scheme(),
            host=req.host(),
            max_render_bytes=req.max_render_bytes,
            max_problem_bytes=req.max_problem_bytes,
        )
        cloned.set_dummy_raw_path(req.raw_path())
        cloned.set_dummy_client_host(req.client_host())
        for i in range(len(req._dummy_headers)):
            ref hdr = req._dummy_headers[i]
            cloned.add_dummy_header(hdr.name, hdr.value)
        if case .some(ref body_alloc) = req._dummy_body:
            cloned.set_dummy_body(body_alloc.as_span())
        if case .some(ref nonce_val) = req._dummy_nonce:
            cloned.set_dummy_nonce(nonce_val)
        if case .some(ref fwd) = req._dummy_forwarded:
            cloned.set_dummy_forwarded(fwd)
        if case .some(ref grant) = req._dummy_identity_grant:
            cloned.set_dummy_identity_grant(grant)
        if case .some(ref otel) = req._dummy_otel_context:
            cloned.set_dummy_otel_context(otel)

    var maybe_rid = req.matched_route_id()
    if case .some(rid) = maybe_rid:
        cloned.set_matched_route(rid, req.matched_route_name())
    else:
        cloned._matched_route_name = req.matched_route_name()

    for i in range(len(req._matchdict)):
        ref entry = req._matchdict[i]
        cloned.set_matchdict_entry(entry.key, entry.value)

    if case .some(ref tbl) = req.route_table():
        cloned.attach_route_table(tbl)

    cloned.view_name = req.view_name.copy()
    cloned.subpath = req.subpath.copy()
    cloned.traversed = req.traversed.copy()
    cloned.virtual_root_path = req.virtual_root_path.copy()
    cloned.context_type_name = req.context_type_name.copy()
    cloned.set_context_acl_lineage(_acl_chain_copy(req.context_acl_lineage))
    if case .some(ref csrf_tok) = req.expected_csrf_token:
        cloned.set_expected_csrf_token(csrf_tok)
    else:
        cloned.expected_csrf_token = None
    cloned.locale_name = req.locale_name.copy()
    cloned.override_renderer = req.override_renderer.copy()
    if case .some(ref pid) = req.principal_id:
        cloned.principal_id = pid.copy()
    else:
        cloned.principal_id = None
    cloned.response = req.response.copy()
    return cloned^


# ---------------------------------------------------------------------------
# 1. Traversal Output (`TraversalResult[Res]`)
# ---------------------------------------------------------------------------


struct TraversalResult[Res: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Result of Pyramid resource-tree traversal (`context`, `root`, `virtual_root`,
    `lineage_names`, `lineage_acls`, `view_name`, `subpath`, `traversed`, `virtual_root_path`).

    Carries `lineage_names` and `lineage_acls` (root-to-context) directly so Pyramid `ACLHelper`
    lineage checks work uniformly on both `Copyable` and move-only resource handles.
    """

    var context: Self.Res
    var root: Self.Res
    var virtual_root: Optional[Self.Res]
    var lineage_names: List[String]
    var lineage_acls: List[List[MerAclAce]]
    var view_name: String
    var subpath: List[String]
    var traversed: List[String]
    var virtual_root_path: List[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Res]()
        MerAclAce.audit_capture()

    def __init__(
        out self,
        *,
        var context: Self.Res,
        var root: Self.Res,
        var virtual_root: Optional[Self.Res],
        var lineage_names: List[String],
        var lineage_acls: List[List[MerAclAce]],
        var view_name: String,
        var subpath: List[String],
        var traversed: List[String],
        var virtual_root_path: List[String],
    ):
        self.context = context^
        self.root = root^
        self.virtual_root = virtual_root^
        self.lineage_names = lineage_names^
        self.lineage_acls = lineage_acls^
        self.view_name = view_name^
        self.subpath = subpath^
        self.traversed = traversed^
        self.virtual_root_path = virtual_root_path^

    def has_virtual_root(self) -> Bool:
        return len(self.virtual_root_path) > 0

    def virtual_root_path_string(self) -> String:
        """Format `self.virtual_root_path` as `""` or `"/seg1/seg2"` for `MerRequest.virtual_root_path`.
        """
        return format_virtual_root_path(self.virtual_root_path)

    def acl_lineage_child_to_root(self) -> List[List[MerAclAce]]:
        """Return ACLs in Pyramid child-to-root order (`[context_acl, parent_acl, ..., root_acl]`).
        """
        var n = len(self.lineage_acls)
        var out = List[List[MerAclAce]]()
        for i in range(n):
            var idx = n - 1 - i
            out.append(self.lineage_acls[idx].copy())
        return out^

    def to_resource_record(
        self, kind: String = String("resource")
    ) -> MerResourceRecord:
        """Snapshot the traversed context's location and ACL lineage as a `MerResourceRecord`.
        """
        var name = String("")
        if len(self.lineage_names) > 0:
            name = self.lineage_names[len(self.lineage_names) - 1].copy()
        var acl = List[MerAclAce]()
        if len(self.lineage_acls) > 0:
            acl = self.lineage_acls[len(self.lineage_acls) - 1].copy()
        return MerResourceRecord(
            name=name,
            kind=kind,
            lineage_names=self.lineage_names.copy(),
            acl=acl^,
            lineage_acls=_acl_chain_copy(self.lineage_acls),
        )


# ---------------------------------------------------------------------------
# 2. Synchronous Pyramid `ResourceTreeTraverser` (`traverse_sync`)
# ---------------------------------------------------------------------------


def _traverse_sync_segments[
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
](
    root: Res,
    vroot_segments: List[String],
    req_segments: List[String],
) -> TraversalResult[Res]:
    var vpath_segments = _concat_segments(vroot_segments, req_segments)
    var vroot_idx = len(vroot_segments) - 1

    var ob = root.copy()
    var vroot = root.copy()
    var lineage_names = List[String]()
    var lineage_acls = List[List[MerAclAce]]()
    lineage_acls.append(root.resource_acl())
    var traversed = List[String]()
    var view_name = String("")
    var subpath = List[String]()

    var total = len(vpath_segments)
    for i in range(total):
        ref seg = vpath_segments[i]
        if _is_view_selector(seg):
            view_name = _strip_view_selector(seg)
            subpath = _slice_strings(vpath_segments, i + 1)
            break
        var maybe_child = ob.lookup_child(seg)
        if maybe_child:
            var child = maybe_child.take()
            traversed.append(seg.copy())
            lineage_names.append(child.resource_name())
            lineage_acls.append(child.resource_acl())
            if i == vroot_idx:
                vroot = child.copy()
            ob = child^
        else:
            view_name = seg.copy()
            subpath = _slice_strings(vpath_segments, i + 1)
            break

    return TraversalResult[Res](
        context=ob^,
        root=root.copy(),
        virtual_root=Optional[Res](vroot^),
        lineage_names=lineage_names^,
        lineage_acls=lineage_acls^,
        view_name=view_name^,
        subpath=subpath^,
        traversed=traversed^,
        virtual_root_path=vroot_segments.copy(),
    )


def _traverse_sync_pure[
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
](
    root: Res,
    path: String,
    vhm_root: String,
) raises MerError[
    E
] -> TraversalResult[Res]:
    var vroot_segments = List[String]()
    if vhm_root.byte_length() > 0:
        vroot_segments = split_traversal_path[E](vhm_root)
    var req_segments = split_traversal_path[E](path)
    return _traverse_sync_segments[Res](root, vroot_segments, req_segments)


def _traverse_sync_mem[
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
](
    root: Res,
    path: String,
    memory: PreparedMemory,
    vhm_root: String,
) raises MerError[E] -> TraversalResult[Res]:
    var vroot_segments = List[String]()
    if vhm_root.byte_length() > 0:
        vroot_segments = split_traversal_path[E](vhm_root, memory)
    var req_segments = split_traversal_path[E](path, memory)
    return _traverse_sync_segments[Res](root, vroot_segments, req_segments)


def traverse_sync[
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable = NoneType,
](
    root: Res,
    path: String,
    vhm_root: String = String(""),
) raises MerError[
    E
] -> TraversalResult[Res]:
    """Run exact Pyramid `ResourceTreeTraverser` synchronously over a `SyncTraversable` tree.

    - Handles `@@view` explicit view selector, missing-child fallback to `view_name` + `subpath`,
      and `X-VHM-Root` (`vhm_root`) virtual hosting.
    - Rejects invalid UTF-8 or `..` escaping above root with `HttpError.bad_request()`.
    """
    return _traverse_sync_pure[Res, E](root, path, vhm_root)


def traverse_sync[
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable = NoneType,
](
    root: Res,
    path: String,
    memory: PreparedMemory,
    vhm_root: String = String(""),
) raises MerError[E] -> TraversalResult[Res]:
    """Run `traverse_sync` decoding URL segments via `effect_server_web.url_decode_utf8`
    inside consumer `memory`.
    """
    return _traverse_sync_mem[Res, E](root, path, memory, vhm_root)


# ---------------------------------------------------------------------------
# 3. Effectful Iterative Pyramid `ResourceTreeTraverser` (`traverse_effect`)
# ---------------------------------------------------------------------------


struct _EffectTraverseState[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](Movable, UnsafeAuditedCapture):
    """Iterative state threaded through `effect.core.iteration.iterate_with_storage`.
    """

    var req: MerRequest[Self.Res.Env]
    var root: Self.Res
    var current: Self.Res
    var virtual_root: Self.Res
    var segments: List[String]
    var vroot_segments: List[String]
    var vroot_idx: Int
    var index: Int
    var lineage_names: List[String]
    var lineage_acls: List[List[MerAclAce]]
    var traversed: List[String]
    var view_name: String
    var subpath: List[String]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRequest[Self.Res.Env].audit_capture()
        require_owned_capture[Self.Res]()
        MerAclAce.audit_capture()

    def __init__(
        out self,
        *,
        var req: MerRequest[Self.Res.Env],
        var root: Self.Res,
        var current: Self.Res,
        var virtual_root: Self.Res,
        var segments: List[String],
        var vroot_segments: List[String],
        vroot_idx: Int,
        var lineage_names: List[String],
        var lineage_acls: List[List[MerAclAce]],
    ):
        self.req = req^
        self.root = root^
        self.current = current^
        self.virtual_root = virtual_root^
        self.segments = segments^
        self.vroot_segments = vroot_segments^
        self.vroot_idx = vroot_idx
        self.index = 0
        self.lineage_names = lineage_names^
        self.lineage_acls = lineage_acls^
        self.traversed = List[String]()
        self.view_name = String("")
        self.subpath = List[String]()
        self.done = False

    def into_result(deinit self) -> TraversalResult[Self.Res]:
        var res = TraversalResult[Self.Res](
            context=self.current^,
            root=self.root^,
            virtual_root=Optional[Self.Res](self.virtual_root^),
            lineage_names=self.lineage_names^,
            lineage_acls=self.lineage_acls^,
            view_name=self.view_name^,
            subpath=self.subpath^,
            traversed=self.traversed^,
            virtual_root_path=self.vroot_segments^,
        )
        _ = self.req^
        _ = self.segments^
        return res^

    def into_result_and_request(
        deinit self,
    ) -> Tuple[TraversalResult[Self.Res], MerRequest[Self.Res.Env]]:
        var res = TraversalResult[Self.Res](
            context=self.current^,
            root=self.root^,
            virtual_root=Optional[Self.Res](self.virtual_root^),
            lineage_names=self.lineage_names^,
            lineage_acls=self.lineage_acls^,
            view_name=self.view_name^,
            subpath=self.subpath^,
            traversed=self.traversed^,
            virtual_root_path=self.vroot_segments^,
        )
        var req = self.req^
        req.view_name = res.view_name.copy()
        req.subpath = res.subpath.copy()
        req.traversed = res.traversed.copy()
        req.virtual_root_path = res.virtual_root_path_string()
        req.set_context_acl_lineage(res.acl_lineage_child_to_root())
        _ = self.segments^
        return (res^, req^)


def _traverse_should_continue[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](state: _EffectTraverseState[Res], env: Res.Env) -> Bool:
    _ = env
    return (not state.done) and (state.index < len(state.segments))


def _apply_child_step[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    var state: _EffectTraverseState[Res],
    var maybe_child: Optional[Res],
    mut env: Res.Env,
) -> Effect[_EffectTraverseState[Res], MerError[Res.Err], Res.Env]:
    _ = env
    var seg = state.segments[state.index].copy()
    if maybe_child:
        var child = maybe_child.take()
        state.traversed.append(seg^)
        state.lineage_names.append(child.resource_name())
        state.lineage_acls.append(child.resource_acl())
        if state.index == state.vroot_idx:
            state.virtual_root = child.copy()
        state.current = child^
        state.index += 1
    else:
        state.view_name = seg^
        state.subpath = _slice_strings(state.segments, state.index + 1)
        state.done = True

    var c: EffectConstruction[MerError[Res.Err], Res.Env]
    try:
        c = state.req.effect_construction[Res.Err]()
    except mem_err:
        _ = state^
        return Effect[
            _EffectTraverseState[Res], MerError[Res.Err], Res.Env
        ].refused(mem_err^, _mer_on_memory[Res.Err])

    return Effect[
        _EffectTraverseState[Res], MerError[Res.Err], Res.Env
    ].from_result_once_with_storage(
        c,
        Outcome[_EffectTraverseState[Res], MerError[Res.Err]].success(state^),
    )


def _traverse_step_body[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    var state: _EffectTraverseState[Res],
    mut env: Res.Env,
) -> Effect[
    _EffectTraverseState[Res], MerError[Res.Err], Res.Env
]:
    _ = env
    var c: EffectConstruction[MerError[Res.Err], Res.Env]
    try:
        c = state.req.effect_construction[Res.Err]()
    except mem_err:
        _ = state^
        return Effect[
            _EffectTraverseState[Res], MerError[Res.Err], Res.Env
        ].refused(mem_err^, _mer_on_memory[Res.Err])

    var seg = state.segments[state.index].copy()
    if _is_view_selector(seg):
        state.view_name = _strip_view_selector(seg)
        state.subpath = _slice_strings(state.segments, state.index + 1)
        state.done = True
        return Effect[
            _EffectTraverseState[Res], MerError[Res.Err], Res.Env
        ].from_result_once_with_storage(
            c,
            Outcome[_EffectTraverseState[Res], MerError[Res.Err]].success(
                state^
            ),
        )

    var current_node = state.current.copy()
    var child_eff = current_node.traverse_child(seg, state.req)
    return child_eff^.flat_map_once_with_storage[
        _EffectTraverseState[Res],
        _EffectTraverseState[Res],
        _apply_child_step[Res],
    ](c, state^)


def _finish_traverse_result[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](cap: NoneType, var state: _EffectTraverseState[Res]) -> TraversalResult[Res]:
    _ = cap
    return state^.into_result()


def _finish_traverse_owned[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](cap: NoneType, var state: _EffectTraverseState[Res]) -> Tuple[
    TraversalResult[Res], MerRequest[Res.Env]
]:
    _ = cap
    return state^.into_result_and_request()


def _build_traverse_loop[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    c: EffectConstruction[MerError[Res.Err], Res.Env],
    var state: _EffectTraverseState[Res],
) -> Effect[_EffectTraverseState[Res], MerError[Res.Err], Res.Env]:
    var initial = Effect[
        _EffectTraverseState[Res], MerError[Res.Err], Res.Env
    ].from_result_once_with_storage(
        c,
        Outcome[_EffectTraverseState[Res], MerError[Res.Err]].success(state^),
    )
    return iterate_with_storage[
        _EffectTraverseState[Res],
        MerError[Res.Err],
        Res.Env,
        _traverse_should_continue[Res],
        _traverse_step_body[Res],
    ](c, initial^)


def _traverse_effect_impl[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    root: Res,
    path: String,
    mut req: MerRequest[Res.Env],
) -> Effect[
    TraversalResult[Res], MerError[Res.Err], Res.Env
]:
    """Run Pyramid `ResourceTreeTraverser` iteratively as an `Effect[TraversalResult[Res], MerError[Res.Err], Res.Env]`.

    - Decodes `path` and `req.header("x-vhm-root")` via `effect_server_web.url_decode_utf8`
      inside `req.construction_memory()`.
    - Applies `virtual_root_path` to `req` immediately (and updates `view_name`, `subpath`,
      `traversed` immediately on 0-step/leading-`@@` paths).
    - Steps through `EffectTraversable.traverse_child` iteratively with `iterate_with_storage`
      (constant stack depth, full async SQL/Cache/Identity support, zero `MutUntrackedOrigin`
      pointer escapes). For multi-step results, pair with `apply_traversal_to_request(result, req)`
      or use `traverse_effect_owned` to thread owned `MerRequest` directly through the `Effect`.
    """
    var vroot_segments = List[String]()
    var vhm_hdr = req.header(VH_ROOT_HEADER)
    if case .some(ref vhm_raw) = vhm_hdr:
        if vhm_raw.byte_length() > 0:
            try:
                vroot_segments = split_traversal_path[Res.Err](
                    vhm_raw, req.construction_memory()
                )
            except err:
                return req.fail[TraversalResult[Res], Res.Err](err^)

    var req_segments: List[String]
    try:
        req_segments = split_traversal_path[Res.Err](
            path, req.construction_memory()
        )
    except err:
        return req.fail[TraversalResult[Res], Res.Err](err^)

    var vpath_segments = _concat_segments(vroot_segments, req_segments)
    var vroot_idx = len(vroot_segments) - 1
    var vroot_str = format_virtual_root_path(vroot_segments)
    req.virtual_root_path = vroot_str.copy()

    var lineage_acls = List[List[MerAclAce]]()
    lineage_acls.append(root.resource_acl())

    # Fast path when no `traverse_child` call is needed (root `/` or leading `@@view`).
    if len(vpath_segments) == 0 or _is_view_selector(vpath_segments[0]):
        var view_name = String("")
        var subpath = List[String]()
        if len(vpath_segments) > 0:
            view_name = _strip_view_selector(vpath_segments[0])
            subpath = _slice_strings(vpath_segments, 1)
        req.view_name = view_name.copy()
        req.subpath = subpath.copy()
        req.traversed = List[String]()
        var immediate = TraversalResult[Res](
            context=root.copy(),
            root=root.copy(),
            virtual_root=Optional[Res](root.copy()),
            lineage_names=List[String](),
            lineage_acls=lineage_acls^,
            view_name=view_name^,
            subpath=subpath^,
            traversed=List[String](),
            virtual_root_path=vroot_segments^,
        )
        req.set_context_acl_lineage(immediate.acl_lineage_child_to_root())
        return req.succeed[TraversalResult[Res], Res.Err](immediate^)

    var c: EffectConstruction[MerError[Res.Err], Res.Env]
    var owned_req: MerRequest[Res.Env]
    try:
        c = req.effect_construction[Res.Err]()
        owned_req = _clone_request_for_traversal(req)
    except mem_err:
        return Effect[TraversalResult[Res], MerError[Res.Err], Res.Env].refused(
            mem_err^, _mer_on_memory[Res.Err]
        )

    var state = _EffectTraverseState[Res](
        req=owned_req^,
        root=root.copy(),
        current=root.copy(),
        virtual_root=root.copy(),
        segments=vpath_segments^,
        vroot_segments=vroot_segments^,
        vroot_idx=vroot_idx,
        lineage_names=List[String](),
        lineage_acls=lineage_acls^,
    )
    var looped = _build_traverse_loop[Res](c, state^)
    return looped^.map_with_storage[
        NoneType, TraversalResult[Res], _finish_traverse_result[Res]
    ](c, NoneType())


def traverse_effect[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    root: Res,
    path: String,
    mut req: MerRequest[Res.Env],
) -> Effect[
    TraversalResult[Res], MerError[Res.Err], Res.Env
]:
    """Run Pyramid `ResourceTreeTraverser` iteratively as an `Effect[TraversalResult[Res], MerError[Res.Err], Res.Env]`.

    - Decodes `path` and `req.header("x-vhm-root")` via `effect_server_web.url_decode_utf8`
      inside `req.construction_memory()`.
    - Applies `virtual_root_path` to `req` immediately (and updates `view_name`, `subpath`,
      `traversed` immediately on 0-step/leading-`@@` paths).
    - Steps through `EffectTraversable.traverse_child` iteratively with `iterate_with_storage`
      (constant stack depth, full async SQL/Cache/Identity support, zero `MutUntrackedOrigin`
      pointer escapes). For multi-step results, pair with `apply_traversal_to_request(result, req)`
      or use `traverse_effect_owned` to thread owned `MerRequest` directly through the `Effect`.
    """
    return _traverse_effect_impl[Res](root, path, req)


def _traverse_effect_owned_impl[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    root: Res,
    path: String,
    var req: MerRequest[Res.Env],
) -> Effect[
    Tuple[TraversalResult[Res], MerRequest[Res.Env]],
    MerError[Res.Err],
    Res.Env,
]:
    """Zero-clone owned variant of `traverse_effect` threading `MerRequest[Res.Env]` directly
    through `iterate_with_storage` and writing `view_name`, `subpath`, `traversed`, and
    `virtual_root_path` onto `req` upon completion inside the `Effect`.
    """
    var c: EffectConstruction[MerError[Res.Err], Res.Env]
    try:
        c = req.effect_construction[Res.Err]()
    except mem_err:
        _ = req^
        return Effect[
            Tuple[TraversalResult[Res], MerRequest[Res.Env]],
            MerError[Res.Err],
            Res.Env,
        ].refused(mem_err^, _mer_on_memory[Res.Err])

    var vroot_segments = List[String]()
    var vhm_hdr = req.header(VH_ROOT_HEADER)
    if case .some(ref vhm_raw) = vhm_hdr:
        if vhm_raw.byte_length() > 0:
            try:
                vroot_segments = split_traversal_path[Res.Err](
                    vhm_raw, req.construction_memory()
                )
            except err:
                _ = req^
                return Effect[
                    Tuple[TraversalResult[Res], MerRequest[Res.Env]],
                    MerError[Res.Err],
                    Res.Env,
                ].from_result_once_with_storage(
                    c,
                    Outcome[
                        Tuple[TraversalResult[Res], MerRequest[Res.Env]],
                        MerError[Res.Err],
                    ].failure(err^),
                )

    var req_segments: List[String]
    try:
        req_segments = split_traversal_path[Res.Err](
            path, req.construction_memory()
        )
    except err:
        _ = req^
        return Effect[
            Tuple[TraversalResult[Res], MerRequest[Res.Env]],
            MerError[Res.Err],
            Res.Env,
        ].from_result_once_with_storage(
            c,
            Outcome[
                Tuple[TraversalResult[Res], MerRequest[Res.Env]],
                MerError[Res.Err],
            ].failure(err^),
        )

    var vpath_segments = _concat_segments(vroot_segments, req_segments)
    var vroot_idx = len(vroot_segments) - 1

    var lineage_acls = List[List[MerAclAce]]()
    lineage_acls.append(root.resource_acl())

    var state = _EffectTraverseState[Res](
        req=req^,
        root=root.copy(),
        current=root.copy(),
        virtual_root=root.copy(),
        segments=vpath_segments^,
        vroot_segments=vroot_segments^,
        vroot_idx=vroot_idx,
        lineage_names=List[String](),
        lineage_acls=lineage_acls^,
    )
    var looped = _build_traverse_loop[Res](c, state^)
    return looped^.map_with_storage[
        NoneType,
        Tuple[TraversalResult[Res], MerRequest[Res.Env]],
        _finish_traverse_owned[Res],
    ](c, NoneType())


def traverse_effect_owned[
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
](
    root: Res,
    path: String,
    var req: MerRequest[Res.Env],
) -> Effect[
    Tuple[TraversalResult[Res], MerRequest[Res.Env]],
    MerError[Res.Err],
    Res.Env,
]:
    """Zero-clone owned variant of `traverse_effect` threading `MerRequest[Res.Env]` directly
    through `iterate_with_storage` and writing `view_name`, `subpath`, `traversed`, and
    `virtual_root_path` onto `req` upon completion inside the `Effect`.
    """
    return _traverse_effect_owned_impl[Res](root, path, req^)


# ---------------------------------------------------------------------------
# 4. Pyramid `ResourceTreeTraverser` Facade
# ---------------------------------------------------------------------------


struct ResourceTreeTraverser(Copyable, ImplicitlyCopyable, Movable):
    """Namespace facade mirroring Pyramid's `pyramid.traversal.ResourceTreeTraverser`.
    """

    comptime VIEW_SELECTOR: StaticString = VIEW_SELECTOR
    comptime VH_ROOT_HEADER: StaticString = VH_ROOT_HEADER

    def __init__(out self):
        pass

    @staticmethod
    def traverse_sync[
        Res: SyncTraversable & Locatable & AclProvider & Copyable,
        E: Movable & Deinitable = NoneType,
    ](
        root: Res,
        path: String,
        vhm_root: String = String(""),
    ) raises MerError[
        E
    ] -> TraversalResult[Res]:
        return _traverse_sync_pure[Res, E](root, path, vhm_root)

    @staticmethod
    def traverse_sync[
        Res: SyncTraversable & Locatable & AclProvider & Copyable,
        E: Movable & Deinitable = NoneType,
    ](
        root: Res,
        path: String,
        memory: PreparedMemory,
        vhm_root: String = String(""),
    ) raises MerError[E] -> TraversalResult[Res]:
        return _traverse_sync_mem[Res, E](root, path, memory, vhm_root)

    @staticmethod
    def traverse_effect[
        Res: EffectTraversable & Locatable & AclProvider & Copyable,
    ](
        root: Res,
        path: String,
        mut req: MerRequest[Res.Env],
    ) -> Effect[
        TraversalResult[Res], MerError[Res.Err], Res.Env
    ]:
        return _traverse_effect_impl[Res](root, path, req)

    @staticmethod
    def traverse_effect_owned[
        Res: EffectTraversable & Locatable & AclProvider & Copyable,
    ](
        root: Res,
        path: String,
        var req: MerRequest[Res.Env],
    ) -> Effect[
        Tuple[TraversalResult[Res], MerRequest[Res.Env]],
        MerError[Res.Err],
        Res.Env,
    ]:
        return _traverse_effect_owned_impl[Res](root, path, req^)
