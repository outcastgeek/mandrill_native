"""Typed HTTP request model (`MerRequest`) supporting both live ASGI 3.0 invocations
and zero-socket unit testing (`MerRequest.dummy(...)`) for `@mpkgs/mer`.

Unparameterized value type owned inside `MerEnv` via `SlotLease[MerRequestState[Services]]`
so tweens, views, lossless `EXCVIEW`, callbacks, and subrequests share one live mutable
request instance without cyclic struct parameters or request cloning.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.memory import unsafe_memcpy
from std.sys import align_of, size_of
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.encoding.owned import EncodingBytes
from effect.schema.codec import JsonWritingCodec, ValidatingCodec
from effect.schema.context import ParsePolicy, SchemaPolicy
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    ASGI_TEXT_UNIT_BYTES,
    ASGI_TEXT_UNIT_SCALARS,
    AccountedMultipartPolicy,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiRouteParam,
    AsgiRouteTable,
    AsgiScope,
    CAsgiHeaderPair,
    CAsgiParamPair,
    CAsgiSlice,
    FieldBounds,
    FormPolicy,
    HasAsgiRequest,
    MultipartPolicy,
    ResourceValidators,
    SsePolicy,
    ValidatorEvaluation,
    asgi_read_http_body_bounded,
    read_path_capture,
    read_scope_route_match,
)
from effect_server_web import (
    ForwardedInfo,
    WebError,
    ascii_lower_eq,
    default_web_writer_policy,
    parse_json_with_schema,
    query_param_value,
    read_scope_web_forwarded,
    read_scope_web_nonce,
)
from effect_server_identity import ScopeIdentityGrant, read_scope_identity_grant
from effect_otel import OtelRequestContext
from effect_html import HtmlNode, render_to_allocation
from ..acl import MerAclAce
from ..identity_types import (
    MerIdentity,
    MerPermissionResult,
    mer_evaluate_identity_permission,
    project_scope_grant_to_identity,
)
from ..config.actions import ACTION_ROUTE, MerActionSpec
from ..config.configurator import MerConfigSpec
from ..config.conflicts import resolve_conflicts
from ..config.introspector import (
    active_route_full_pattern,
    active_route_index,
    active_static_view_prefix,
    assert_permission_registered,
)
from .errors import HttpError, MerError
from .json_writable import (
    MerJsonWritable,
    render_writable_json,
    rfc8259_max_depth_for_bytes,
)
from .multipart import (
    MerFormParams,
    MerMultipartStream,
    allocation_to_string,
    mer_cookie_optional,
    mer_cookie_required,
    mer_header_optional,
    mer_header_required,
    mer_query_flag,
    mer_query_optional,
    mer_query_required,
)
from .response import (
    MerHeader,
    MerResponse,
    MerResponseDraft,
    _mer_on_asgi,
    _mer_on_memory,
)
from .sse import read_sse_cursor_string
from .url_helpers import (
    QueryParam,
    RouteParamSpec,
    assert_valid_route_params,
    assert_valid_static_view,
    resolve_url_origin,
    url_append_elements_query_anchor,
    url_build_pattern_path_infallible,
    url_build_resource_path,
    url_is_external,
    url_join_static_path,
)
from .validators import check_preconditions_raw, check_preconditions_scope


# ---------------------------------------------------------------------------
# Internal Helpers (FieldBounds, Dummy Cookie & Method Resolution)
# ---------------------------------------------------------------------------


def _validate_field_bounds(bounds: FieldBounds) raises AsgiError:
    if bounds.max_count <= 0 or bounds.max_len <= 0:
        raise AsgiError.config()
    if (
        bounds.text_unit != ASGI_TEXT_UNIT_BYTES
        and bounds.text_unit != ASGI_TEXT_UNIT_SCALARS
    ):
        raise AsgiError.config()


def _validate_text_len(
    raw: Span[mut=False, UInt8, _], max_len: Int, text_unit: UInt8
) raises AsgiError:
    if text_unit == ASGI_TEXT_UNIT_BYTES:
        if len(raw) > max_len:
            raise AsgiError.output_limit()
        return
    if text_unit == ASGI_TEXT_UNIT_SCALARS:
        var decoded: String
        try:
            var valid = StringSpan(from_utf8=raw)
            decoded = String(valid)
        except err:
            _ = err
            raise AsgiError.invalid()
        if decoded.count_codepoints() > max_len:
            raise AsgiError.output_limit()
        return
    raise AsgiError.config()


def _copy_span_to_region(
    raw: Span[mut=False, UInt8, _], alloc: RegionAllocator
) raises AsgiError -> RegionAllocation:
    var n = len(raw)
    var out: RegionAllocation
    try:
        out = alloc.allocate_bytes(n, 1)
    except err:
        raise AsgiError.from_memory(err)
    if n > 0:
        unsafe_memcpy(
            dest=out.mutable_span().unsafe_ptr(),
            src=raw.unsafe_ptr(),
            count=n,
        )
    return out^


def _resolve_standard_method_static(method: String) -> Optional[StaticString]:
    var b = method.as_bytes()
    if ascii_lower_eq(b, "GET"):
        return StaticString("GET")
    if ascii_lower_eq(b, "HEAD"):
        return StaticString("HEAD")
    if ascii_lower_eq(b, "POST"):
        return StaticString("POST")
    if ascii_lower_eq(b, "PUT"):
        return StaticString("PUT")
    if ascii_lower_eq(b, "DELETE"):
        return StaticString("DELETE")
    if ascii_lower_eq(b, "PATCH"):
        return StaticString("PATCH")
    if ascii_lower_eq(b, "OPTIONS"):
        return StaticString("OPTIONS")
    if ascii_lower_eq(b, "TRACE"):
        return StaticString("TRACE")
    if ascii_lower_eq(b, "CONNECT"):
        return StaticString("CONNECT")
    return None


def _is_valid_sse_cursor_bytes(raw: Span[mut=False, UInt8, _]) -> Bool:
    for i in range(len(raw)):
        var c = raw[i]
        if c == UInt8(0) or c == UInt8(10) or c == UInt8(13):
            return False
    return True


def _span_eq_static(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var exp = expected.as_bytes()
    if len(raw) != len(exp):
        return False
    for i in range(len(exp)):
        if raw[i] != exp[i]:
            return False
    return True


def _upsert_kv(
    mut keys: List[String],
    mut values: List[String],
    key: String,
    value: String,
):
    for i in range(len(keys)):
        if keys[i] == key:
            values[i] = value.copy()
            return
    keys.append(key.copy())
    values.append(value.copy())


# ---------------------------------------------------------------------------
# 1. Explicit Route Matchdict Entry (`MerMatchEntry`)
# ---------------------------------------------------------------------------


struct MerMatchEntry(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned `(key, value)` entry in `MerRequest`'s route matchdict."""

    var key: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.value = copy.value.copy()

    def key_equals(self, expected: StaticString) -> Bool:
        return _span_eq_static(self.key.as_bytes(), expected)

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerMatchEntry(key=", self.key, ", value=", self.value, ")"
        )


# ---------------------------------------------------------------------------
# 2. Unparameterized Typed Request Value (`MerRequest`)
# ---------------------------------------------------------------------------


struct MerRequest(Movable, UnsafeAuditedCapture):
    """Per-request Pyramid-style request value carrying ASGI metadata, Layer-1 extension
    projections, Phase 0A input/validator/SSE/body operations, traversal metadata, staged
    `response: MerResponseDraft`, Pyramid 2.0 security helpers, and Effect construction helpers.

    Supports both live ASGI invocations (`MerRequest.from_asgi`) and zero-socket unit tests
    (`MerRequest.dummy`). Exclusively owned inside `MerEnv` via `SlotLease[MerRequestState]`.
    """

    var _is_live: Bool
    var _scope: Optional[AsgiScope]
    var _conn: Optional[AsgiConnection]
    var _construction: PreparedMemory
    var _payload_alloc: RegionAllocator

    # Dummy-mode request fields (unused on live ASGI requests)
    var _dummy_method: String
    var _dummy_path: String
    var _dummy_raw_path: String
    var _dummy_query_string: String
    var _dummy_scheme: String
    var _dummy_host: String
    var _dummy_client_host: String
    var _dummy_headers: List[MerHeader]
    var _dummy_body: Optional[RegionAllocation]
    var _dummy_nonce: Optional[String]
    var _dummy_forwarded: Optional[ForwardedInfo]
    var _dummy_identity_grant: Optional[ScopeIdentityGrant]
    var _dummy_otel_context: Optional[OtelRequestContext]

    # Route match state
    var _matched_route_id: Optional[UInt32]
    var _matched_route_name: String
    var _matchdict: List[MerMatchEntry]
    var _route_table: Optional[AsgiRouteTable]

    # Public Pyramid traversal / context / renderer / staged response / tx metadata
    var view_name: String
    var subpath: List[String]
    var traversed: List[String]
    var virtual_root_path: String
    var locale_name: String
    var override_renderer: String
    var principal_id: Optional[String]
    var context_type_name: String
    var context_acl_lineage: List[List[MerAclAce]]
    var expected_csrf_token: Optional[String]
    var response: MerResponseDraft
    var max_render_bytes: Int
    var max_problem_bytes: Int
    var _dbsession_doomed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()
        AsgiScope.audit_capture()
        AsgiConnection.audit_capture()
        AsgiRouteTable.audit_capture()
        MerAclAce.audit_capture()
        MerHeader.audit_capture()
        MerMatchEntry.audit_capture()
        MerResponseDraft.audit_capture()
        ForwardedInfo.audit_capture()
        ScopeIdentityGrant.audit_capture()
        OtelRequestContext.audit_capture()

    def __init__(
        out self,
        *,
        is_live: Bool,
        scope: Optional[AsgiScope],
        conn: Optional[AsgiConnection],
        var construction: PreparedMemory,
        var payload_alloc: RegionAllocator,
        dummy_method: String = String(""),
        dummy_path: String = String(""),
        dummy_query_string: String = String(""),
        dummy_scheme: String = String(""),
        dummy_host: String = String(""),
        matched_route_id: Optional[UInt32] = None,
        var principal_id: Optional[String] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ):
        self._is_live = is_live
        self._scope = scope
        self._conn = conn
        self._construction = construction^
        self._payload_alloc = payload_alloc^
        self._dummy_method = dummy_method.copy()
        self._dummy_path = dummy_path.copy()
        self._dummy_raw_path = dummy_path.copy()
        self._dummy_query_string = dummy_query_string.copy()
        self._dummy_scheme = dummy_scheme.copy()
        self._dummy_host = dummy_host.copy()
        self._dummy_client_host = String("")
        self._dummy_headers = List[MerHeader]()
        self._dummy_body = None
        self._dummy_nonce = None
        self._dummy_forwarded = None
        self._dummy_identity_grant = None
        self._dummy_otel_context = None
        var rid: Optional[UInt32] = None
        if case .some(v) = matched_route_id:
            rid = v
        self._matched_route_id = rid^
        self._matched_route_name = String("")
        self._matchdict = List[MerMatchEntry]()
        self._route_table = None
        self.view_name = String("")
        self.subpath = List[String]()
        self.traversed = List[String]()
        self.virtual_root_path = String("")
        self.locale_name = String("")
        self.override_renderer = String("")
        self.principal_id = principal_id^
        self.context_type_name = String("*")
        self.context_acl_lineage = List[List[MerAclAce]]()
        self.expected_csrf_token = None
        self.response = MerResponseDraft()
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes
        self._dbsession_doomed = False

    # -----------------------------------------------------------------------
    # Constructors (`from_asgi` & `dummy`)
    # -----------------------------------------------------------------------

    @staticmethod
    def from_asgi(
        scope: AsgiScope,
        conn: AsgiConnection,
        construction: PreparedMemory,
        payload_alloc: RegionAllocator,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) raises MemoryError -> Self:
        """Construct a live request bound to an active ASGI 3.0 `scope` and `conn`.
        """
        var c_mem = construction.try_clone()
        var p_alloc = payload_alloc.try_clone()
        var route_id: Optional[UInt32] = None
        if case .some(rm) = read_scope_route_match(scope):
            route_id = rm.route_id
        var principal: Optional[String] = None
        if case .some(grant) = read_scope_identity_grant(scope):
            if grant.authenticated and grant.username.byte_length() > 0:
                principal = grant.username.copy()
        return Self(
            is_live=True,
            scope=scope,
            conn=conn,
            construction=c_mem^,
            payload_alloc=p_alloc^,
            matched_route_id=route_id,
            principal_id=principal^,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
        )

    @staticmethod
    def dummy(
        method: String,
        path: String,
        construction: PreparedMemory,
        payload_alloc: RegionAllocator,
        query_string: String = String(""),
        scheme: String = String("http"),
        host: String = String("localhost"),
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) raises MemoryError -> Self:
        """Construct a zero-socket dummy request backed by consumer `construction` and `payload_alloc`.
        """
        var c_mem = construction.try_clone()
        var p_alloc = payload_alloc.try_clone()
        return Self(
            is_live=False,
            scope=None,
            conn=None,
            construction=c_mem^,
            payload_alloc=p_alloc^,
            dummy_method=method,
            dummy_path=path,
            dummy_query_string=query_string,
            dummy_scheme=scheme,
            dummy_host=host,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
        )

    # -----------------------------------------------------------------------
    # Dummy-Mode Test Mutators (No-Ops on Live Scopes Unless Needed)
    # -----------------------------------------------------------------------

    def set_dummy_header(mut self, name: String, value: String):
        """Replace any dummy request header(s) matching `name` (case-insensitive).
        """
        var kept = List[MerHeader]()
        for i in range(len(self._dummy_headers)):
            if not self._dummy_headers[i].name_equals_str(name):
                kept.append(self._dummy_headers[i].copy())
        kept.append(MerHeader(name, value))
        self._dummy_headers = kept^

    def add_dummy_header(mut self, name: String, value: String):
        """Append a dummy request header without replacing earlier occurrences.
        """
        self._dummy_headers.append(MerHeader(name, value))

    def set_dummy_body(
        mut self, data: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        """Stage dummy request body bytes directly in `self._payload_alloc` (zero heap escapes).
        """
        var n = len(data)
        var alloc = self._payload_alloc.allocate_bytes(n, 1)
        if n > 0:
            unsafe_memcpy(
                dest=alloc.mutable_span().unsafe_ptr(),
                src=data.unsafe_ptr(),
                count=n,
            )
        self._dummy_body = alloc^

    def set_dummy_body_text(mut self, text: String) raises MemoryError:
        """Stage UTF-8 dummy request body text directly in `self._payload_alloc`.
        """
        self.set_dummy_body(text.as_bytes())

    def set_dummy_raw_path(mut self, raw_path: String):
        self._dummy_raw_path = raw_path.copy()

    def set_dummy_client_host(mut self, client_host: String):
        self._dummy_client_host = client_host.copy()

    def set_dummy_nonce(mut self, nonce: String):
        self._dummy_nonce = nonce.copy()

    def set_dummy_forwarded(mut self, forwarded: ForwardedInfo):
        self._dummy_forwarded = forwarded.copy()

    def set_dummy_identity_grant(mut self, grant: ScopeIdentityGrant):
        if grant.authenticated and grant.username.byte_length() > 0:
            self.principal_id = grant.username.copy()
        self._dummy_identity_grant = grant.copy()

    def set_dummy_otel_context(mut self, ctx: OtelRequestContext):
        self._dummy_otel_context = ctx.copy()

    # -----------------------------------------------------------------------
    # Request Inspection & Pyramid Properties
    # -----------------------------------------------------------------------

    def is_live(self) -> Bool:
        return self._is_live

    def scope(self) -> Optional[AsgiScope]:
        return self._scope

    def connection(self) -> Optional[AsgiConnection]:
        return self._conn

    def method(self) -> String:
        if case .some(sc) = self._scope:
            return sc.method_string()
        return self._dummy_method.copy()

    def method_is_unsafe(self) -> Bool:
        """Return True for RFC 9110 state-mutating methods (`POST`, `PUT`, `PATCH`, `DELETE`)."""
        var m = self.method()
        var mb = m.as_bytes()
        return (
            ascii_lower_eq(mb, "POST")
            or ascii_lower_eq(mb, "PUT")
            or ascii_lower_eq(mb, "PATCH")
            or ascii_lower_eq(mb, "DELETE")
        )

    def dbsession_is_doomed(self) -> Bool:
        """Return True iff the active `mer_tm` transaction was marked `.doom()`."""
        return self._dbsession_doomed

    def mark_dbsession_doomed(mut self):
        """Mark the active `mer_tm` transaction doomed (forces rollback on exit)."""
        self._dbsession_doomed = True

    def clear_dbsession_doomed(mut self):
        """Reset doomed flag on transaction boundary start/retry."""
        self._dbsession_doomed = False

    def query_param(self, name: StaticString) -> String:
        """Convenience query-string lookup returning the decoded first value or `""`."""
        var qs = self.query_string()
        if qs.byte_length() == 0:
            return String("")
        return query_param_value(StringSpan(qs), name)

    def is_websocket(self) -> Bool:
        """Return True iff this request wraps a live ASGI WebSocket upgrade scope."""
        if case .some(sc) = self._scope:
            return sc.is_websocket()
        return False

    def path(self) -> String:
        if case .some(sc) = self._scope:
            return sc.path_string()
        return self._dummy_path.copy()

    def raw_path(self) -> String:
        if case .some(sc) = self._scope:
            return sc.raw_path_string()
        return self._dummy_raw_path.copy()

    def query_string(self) -> String:
        if case .some(sc) = self._scope:
            return sc.query_string()
        return self._dummy_query_string.copy()

    def scheme(self) -> String:
        if case .some(sc) = self._scope:
            return sc.scheme_string()
        return self._dummy_scheme.copy()

    def host(self) -> String:
        var hdr_host = self.header("host")
        if case .some(h) = hdr_host:
            if h.byte_length() > 0:
                return h.copy()
        if case .some(sc) = self._scope:
            return sc.server_host_string()
        return self._dummy_host.copy()

    def client_host(self) -> String:
        if case .some(sc) = self._scope:
            return sc.client_host_string()
        return self._dummy_client_host.copy()

    def header(self, name: StaticString) -> Optional[String]:
        """Look up the first request header matching `name` using ASCII case-insensitive comparison.
        """
        if case .some(sc) = self._scope:
            var n = sc.header_count()
            for i in range(n):
                if case .some(hdr) = sc.header_at(i):
                    if ascii_lower_eq(hdr.name_bytes(), name):
                        return hdr.value_string()
            return None
        for i in range(len(self._dummy_headers)):
            if self._dummy_headers[i].name_equals(name):
                return self._dummy_headers[i].value.copy()
        return None

    def content_type(self) -> Optional[String]:
        return self.header("content-type")

    def accept(self) -> Optional[String]:
        return self.header("accept")

    def if_none_match(self) -> Optional[String]:
        return self.header("if-none-match")

    def if_modified_since(self) -> Optional[String]:
        return self.header("if-modified-since")

    def matched_route_id(self) -> Optional[UInt32]:
        if case .some(rid) = self._matched_route_id:
            return rid
        return None

    def matched_route_name(self) -> String:
        return self._matched_route_name.copy()

    def set_matched_route(mut self, id: UInt32, name: String):
        self._matched_route_id = id
        self._matched_route_name = name.copy()

    def clear_matched_route(mut self):
        self._matched_route_id = None
        self._matched_route_name = String("")

    def attach_route_table(mut self, table: AsgiRouteTable) raises MemoryError:
        """Attach a shared handle to the mounted Phase 0A `AsgiRouteTable` (1 atomic refcount bump).
        """
        self._route_table = table.try_clone()

    def has_route_table(self) -> Bool:
        """Return True iff this request carries a mounted Phase 0A `AsgiRouteTable`.
        """
        return Bool(self._route_table)

    def route_table(ref self) -> ref[self] Optional[AsgiRouteTable]:
        """Borrow this request's optional mounted Phase 0A `AsgiRouteTable`."""
        return self._route_table

    def matchdict(self, key: StaticString) -> Optional[String]:
        """Look up a matched route capture by `key`.

        Checks explicit `matchdict` entries first, then Phase 0A `read_path_capture`
        (percent-decoded via `effect_server::path_capture`) and zero-copy `EXT_ASGI_ROUTE_MATCH`
        on live ASGI scopes.
        """
        for i in range(len(self._matchdict)):
            if self._matchdict[i].key_equals(key):
                return self._matchdict[i].value.copy()
        if case .some(sc) = self._scope:
            try:
                var cap = read_path_capture(sc, key, self._payload_alloc)
                if case .some(ref alloc) = cap:
                    return allocation_to_string(alloc)
            except:
                pass
            if case .some(rm) = read_scope_route_match(sc):
                return rm.find_capture_string(key)
        return None

    def matchdict_or(self, key: StaticString, default: String) -> String:
        """Look up a matched route capture by `key`, returning `default` if absent or empty.
        """
        var found = self.matchdict(key)
        if case .some(ref val) = found:
            if val.byte_length() > 0:
                return val.copy()
        return default.copy()

    def set_matchdict_entry(mut self, key: String, val: String):
        """Set or overwrite an explicit `matchdict` entry."""
        for i in range(len(self._matchdict)):
            if self._matchdict[i].key == key:
                self._matchdict[i].value = val.copy()
                return
        self._matchdict.append(MerMatchEntry(key, val))

    def has_matchdict(self, key: StaticString) -> Bool:
        return Bool(self.matchdict(key))

    def set_override_renderer(mut self, name: String):
        self.override_renderer = name.copy()

    def set_context_acl_lineage(mut self, var lineage: List[List[MerAclAce]]):
        """Replace the traversed child-to-root resource ACL lineage for authorization checks.
        """
        self.context_acl_lineage = lineage^

    def set_expected_csrf_token(mut self, token: String):
        """Set the expected per-request CSRF token for automatic CSRF enforcement.
        """
        self.expected_csrf_token = token.copy()

    # -----------------------------------------------------------------------
    # Layer-1 Extension Projections (`effect_server_web`, `effect_server_identity`, `effect_otel`)
    # -----------------------------------------------------------------------

    def nonce(self) -> Optional[String]:
        """Read per-request cryptographic CSP `ResponseNonce` via `effect_server_web`.
        """
        if case .some(sc) = self._scope:
            return read_scope_web_nonce(sc)
        if case .some(ref n) = self._dummy_nonce:
            return n.copy()
        return None

    def forwarded(self) -> Optional[ForwardedInfo]:
        """Read validated `ForwardedTransport` metadata via `effect_server_web`.
        """
        if case .some(sc) = self._scope:
            return read_scope_web_forwarded(sc)
        if case .some(ref info) = self._dummy_forwarded:
            return info.copy()
        return None

    def identity_grant(self) -> Optional[ScopeIdentityGrant]:
        """Read projected unforgeable `EXT_IDENTITY_GRANT` claims via `effect_server_identity`.
        """
        if case .some(sc) = self._scope:
            return read_scope_identity_grant(sc)
        if case .some(ref g) = self._dummy_identity_grant:
            return g.copy()
        return None

    def antiforgery_verified(self) -> Bool:
        """Return True iff Layer-1 `identity_rs` `selected_antiforgery_stage` minted a valid
        method+URI-bound `ProtectedRequestGrant` for this request.
        """
        if case .some(ref g) = self.identity_grant():
            return g.has_protected_request_grant()
        return False

    def identity(self) -> MerIdentity:
        """Pyramid 2.0 `request.identity`: project unforgeable `EXT_IDENTITY_GRANT`
        (including user + role permission claims from `effect_identity_role_claims`) into `MerIdentity`.

        Falls back to `self.principal_id` ONLY on zero-socket dummy requests (never on live ASGI scopes).
        """
        if case .some(ref grant) = self.identity_grant():
            return project_scope_grant_to_identity(grant)
        if not self._is_live:
            if case .some(ref uid) = self.principal_id:
                if uid.byte_length() > 0:
                    return MerIdentity.authenticated_user(uid)
        return MerIdentity.anonymous()

    def authenticated_userid(self) -> Optional[String]:
        """Pyramid 2.0 `request.authenticated_userid`: return authenticated user ID or `None`."""
        var ident = self.identity()
        if not ident.authenticated:
            return None
        if case .some(ref uid) = ident.userid:
            return uid.copy()
        return None

    def is_authenticated(self) -> Bool:
        """Pyramid 2.0 `request.is_authenticated`: return True iff authenticated."""
        return self.identity().authenticated

    def has_permission(self, permission: String) -> MerPermissionResult:
        """Pyramid 2.0 `request.has_permission(permission)` over `self.context_acl_lineage`
        (if non-empty) or projected RBAC/CBAC claims (always fail-closed).
        """
        return mer_evaluate_identity_permission(
            self.identity(), self.context_acl_lineage, permission
        )

    def has_permission(
        self, permission: String, acl_lineage: List[List[MerAclAce]]
    ) -> MerPermissionResult:
        """Pyramid 2.0 `request.has_permission(permission, context_acl)` over an explicit resource ACL lineage."""
        return mer_evaluate_identity_permission(
            self.identity(), acl_lineage, permission
        )

    def has_permission[
        Cfg: MerConfigSpec, permission: StaticString
    ](self) -> MerPermissionResult:
        """Compile-time-checked Pyramid `request.has_permission[Cfg, "perm"]()`.

        Verifies `permission` was declared via `Configurator.add_permission[permission]()`
        whenever `Cfg` declares registered permissions, catching typos at compile time.
        """
        assert_permission_registered[Cfg.ActionsType, permission]()
        return self.has_permission(String(permission))

    def has_permission[
        Cfg: MerConfigSpec, permission: StaticString
    ](self, acl_lineage: List[List[MerAclAce]]) -> MerPermissionResult:
        """Compile-time-checked Pyramid `request.has_permission[Cfg, "perm"](acl_lineage)`."""
        assert_permission_registered[Cfg.ActionsType, permission]()
        return self.has_permission(String(permission), acl_lineage)

    def otel_context(self) -> Optional[OtelRequestContext]:
        """Read projected `EXT_OTEL_CONTEXT` trace context via `effect_otel`."""
        if case .some(sc) = self._scope:
            return OtelRequestContext.from_scope(sc)
        if case .some(ref ctx) = self._dummy_otel_context:
            return ctx.copy()
        return None

    # -----------------------------------------------------------------------
    # Delegated Phase 0A Structured Field Extractors (Query / Header / Cookie)
    # -----------------------------------------------------------------------

    def query_optional(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Extract an optional unique query parameter into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_query_optional(sc, name, bounds, self._payload_alloc)
        _validate_field_bounds(bounds)
        var params = MerFormParams.decode_url_encoded(
            self._dummy_query_string.as_bytes(), self._payload_alloc
        )
        var maybe = params.get_optional_unique(name)
        if case .some(pair) = maybe:
            var vb = pair.value_bytes()
            _validate_text_len(vb, bounds.max_len, bounds.text_unit)
            return _copy_span_to_region(vb, self._payload_alloc)
        return None

    def query_required(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> RegionAllocation:
        """Extract a required unique query parameter into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_query_required(sc, name, bounds, self._payload_alloc)
        var maybe = self.query_optional(name, bounds)
        if maybe:
            return maybe.take()
        raise AsgiError.invalid()

    def query_flag(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> Bool:
        """Check presence of a unique query flag via `asgi.input` (rejects duplicates).
        """
        if case .some(sc) = self._scope:
            return mer_query_flag(sc, name, bounds)
        _validate_field_bounds(bounds)
        var params = MerFormParams.decode_url_encoded(
            self._dummy_query_string.as_bytes(), self._payload_alloc
        )
        return params.flag(name)

    def header_optional(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Extract an optional unique request header into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_header_optional(sc, name, bounds, self._payload_alloc)
        _validate_field_bounds(bounds)
        var matched_idx = -1
        var matches = 0
        for i in range(len(self._dummy_headers)):
            if self._dummy_headers[i].name_equals(name):
                matches += 1
                if matches == 1:
                    matched_idx = i
                else:
                    raise AsgiError.invalid()
        if matched_idx < 0:
            return None
        var vb = self._dummy_headers[matched_idx].value.as_bytes()
        _validate_text_len(vb, bounds.max_len, bounds.text_unit)
        return _copy_span_to_region(vb, self._payload_alloc)

    def header_required(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> RegionAllocation:
        """Extract a required unique request header into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_header_required(sc, name, bounds, self._payload_alloc)
        var maybe = self.header_optional(name, bounds)
        if maybe:
            return maybe.take()
        raise AsgiError.invalid()

    def cookie_optional(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Extract an optional unique request cookie into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_cookie_optional(sc, name, bounds, self._payload_alloc)
        _validate_field_bounds(bounds)
        var found_hdr = -1
        var found_start = 0
        var found_end = 0
        var matches = 0
        var nb = name.as_bytes()
        var m = len(nb)
        for h_idx in range(len(self._dummy_headers)):
            if not self._dummy_headers[h_idx].name_equals("cookie"):
                continue
            var cb = self._dummy_headers[h_idx].value.as_bytes()
            var n = len(cb)
            var pos = 0
            while pos < n:
                while pos < n and (
                    cb[pos] == UInt8(32)
                    or cb[pos] == UInt8(9)
                    or cb[pos] == UInt8(59)
                ):
                    pos += 1
                var start = pos
                while pos < n and cb[pos] != UInt8(59):
                    pos += 1
                var end = pos
                while end > start and (
                    cb[end - 1] == UInt8(32) or cb[end - 1] == UInt8(9)
                ):
                    end -= 1
                var eq = -1
                for i in range(start, end):
                    if cb[i] == UInt8(ord("=")):
                        eq = i
                        break
                if eq >= 0 and (eq - start) == m:
                    var same = True
                    for j in range(m):
                        if cb[start + j] != nb[j]:
                            same = False
                            break
                    if same:
                        matches += 1
                        if matches == 1:
                            found_hdr = h_idx
                            found_start = eq + 1
                            found_end = end
                        else:
                            raise AsgiError.invalid()
        if found_hdr < 0:
            return None
        var val_span = self._dummy_headers[found_hdr].value.as_bytes()[
            found_start:found_end
        ]
        _validate_text_len(val_span, bounds.max_len, bounds.text_unit)
        return _copy_span_to_region(val_span, self._payload_alloc)

    def cookie_required(
        self, name: StaticString, bounds: FieldBounds
    ) raises AsgiError -> RegionAllocation:
        """Extract a required unique request cookie into `self._payload_alloc` via `asgi.input`.
        """
        if case .some(sc) = self._scope:
            return mer_cookie_required(sc, name, bounds, self._payload_alloc)
        var maybe = self.cookie_optional(name, bounds)
        if maybe:
            return maybe.take()
        raise AsgiError.invalid()

    # -----------------------------------------------------------------------
    # Delegated Phase 0A Body, Form, Multipart, Validator & SSE Operations
    # -----------------------------------------------------------------------

    def _read_dummy_body_bounded[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, max_bytes: Int) -> Effect[EncodingBytes, MerError[E], R]:
        if max_bytes < 0:
            return self.fail[EncodingBytes, E, R](
                MerError[E].from_asgi(AsgiError.invalid())
            )
        var out: EncodingBytes
        try:
            out = EncodingBytes(self._construction)
        except mem_err:
            return self.fail[EncodingBytes, E, R](
                MerError[E].from_memory(mem_err)
            )
        if case .some(ref body_alloc) = self._dummy_body:
            var span = body_alloc.as_span()
            var n = len(span)
            if n > max_bytes:
                _ = out^
                return self.fail[EncodingBytes, E, R](
                    MerError[E].from_asgi(AsgiError.output_limit())
                )
            if n > 0:
                try:
                    out.reserve_exact(n)
                    out.extend(span)
                except mem_err:
                    _ = out^
                    return self.fail[EncodingBytes, E, R](
                        MerError[E].from_memory(mem_err)
                    )
        return self.succeed[EncodingBytes, E, R](out^)

    def _read_dummy_form[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, policy: FormPolicy) -> Effect[MerFormParams, MerError[E], R]:
        try:
            _ = policy.to_c()
        except err:
            return self.fail[MerFormParams, E, R](MerError[E].from_asgi(err))
        var params: MerFormParams
        try:
            if case .some(ref body_alloc) = self._dummy_body:
                var span = body_alloc.as_span()
                if len(span) > policy.max_body_bytes:
                    raise AsgiError.output_limit()
                params = MerFormParams.decode_url_encoded(
                    span, self._payload_alloc, policy.reject_raw_semicolons
                )
            else:
                params = MerFormParams.decode_url_encoded_static(
                    StaticString(""),
                    self._payload_alloc,
                    policy.reject_raw_semicolons,
                )
            if params.pair_count() > policy.max_fields:
                raise AsgiError.output_limit()
            for i in range(params.pair_count()):
                if case .some(pair) = params.pair_at(i):
                    _validate_text_len(
                        pair.value_bytes(),
                        policy.max_value_len,
                        policy.text_unit,
                    )
                    var kb = pair.key_bytes()
                    var same_key_count = 0
                    for j in range(params.pair_count()):
                        if case .some(other) = params.pair_at(j):
                            var ob = other.key_bytes()
                            if len(kb) == len(ob):
                                var same = True
                                for k in range(len(kb)):
                                    if kb[k] != ob[k]:
                                        same = False
                                        break
                                if same:
                                    same_key_count += 1
                    if same_key_count > policy.max_values_per_field:
                        raise AsgiError.output_limit()
        except err:
            return self.fail[MerFormParams, E, R](MerError[E].from_asgi(err))
        return self.succeed[MerFormParams, E, R](params^)

    def read_body_bounded[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, max_bytes: Int) -> Effect[EncodingBytes, MerError[E], R]:
        """Read HTTP request body into `R`-backed `EncodingBytes` enforcing explicit `max_bytes`."""
        if self._is_live:
            var c: EffectConstruction[MerError[E], R]
            try:
                c = EffectConstruction[MerError[E], R](
                    self._construction.try_clone(), _mer_on_memory[E]
                )
            except mem_err:
                return Effect[EncodingBytes, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            return asgi_read_http_body_bounded[
                MerError[E], R, _mer_on_asgi[E], _mer_on_memory[E]
            ](c, max_bytes)
        return self._read_dummy_body_bounded[E, R](max_bytes)

    def read_dummy_body_bounded[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, max_bytes: Int) -> Effect[EncodingBytes, MerError[E], R]:
        """Read bounded dummy request body when `R` carries `HasMemory` without `HasAsgiRequest`."""
        if self._is_live:
            return self.fail[EncodingBytes, E, R](
                MerError[E].config(
                    String(
                        "live read_body_bounded requires R conforming to"
                        " HasAsgiRequest"
                    )
                )
            )
        return self._read_dummy_body_bounded[E, R](max_bytes)

    def read_form[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, policy: FormPolicy) -> Effect[MerFormParams, MerError[E], R]:
        """Read and parse a URL-encoded form body into `self._payload_alloc` via `MerFormParams.read_form`."""
        if self._is_live:
            var c: EffectConstruction[MerError[E], R]
            var alloc_clone: RegionAllocator
            try:
                c = EffectConstruction[MerError[E], R](
                    self._construction.try_clone(), _mer_on_memory[E]
                )
                alloc_clone = self._payload_alloc.try_clone()
            except mem_err:
                return Effect[MerFormParams, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            return MerFormParams.read_form[MerError[E], R](
                c, _mer_on_asgi[E], policy, alloc_clone^
            )
        return self._read_dummy_form[E, R](policy)

    def read_dummy_form[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, policy: FormPolicy) -> Effect[MerFormParams, MerError[E], R]:
        """Read and parse a dummy URL-encoded form body when `R` lacks `HasAsgiRequest`."""
        if self._is_live:
            return self.fail[MerFormParams, E, R](
                MerError[E].config(
                    String(
                        "live read_form requires R conforming to HasAsgiRequest"
                    )
                )
            )
        return self._read_dummy_form[E, R](policy)

    def read_accounted_multipart[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, policy: AccountedMultipartPolicy) -> Effect[
        MerFormParams, MerError[E], R
    ]:
        """Collect accounted non-file multipart fields into `self._payload_alloc` via `asgi.input`."""
        if not self._is_live:
            return self.fail[MerFormParams, E, R](
                MerError[E].config(
                    String(
                        "read_accounted_multipart requires a live ASGI request"
                    )
                )
            )
        var c: EffectConstruction[MerError[E], R]
        var alloc_clone: RegionAllocator
        try:
            c = EffectConstruction[MerError[E], R](
                self._construction.try_clone(), _mer_on_memory[E]
            )
            alloc_clone = self._payload_alloc.try_clone()
        except mem_err:
            return Effect[MerFormParams, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        return MerFormParams.read_accounted_multipart[MerError[E], R](
            c, _mer_on_asgi[E], policy, alloc_clone^
        )

    def open_multipart[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](self, policy: MultipartPolicy) -> Effect[
        MerMultipartStream, MerError[E], R
    ]:
        """Open a streaming backpressure `MerMultipartStream` via `asgi.input`."""
        if not self._is_live:
            return self.fail[MerMultipartStream, E, R](
                MerError[E].config(
                    String("open_multipart requires a live ASGI request")
                )
            )
        var c: EffectConstruction[MerError[E], R]
        try:
            c = EffectConstruction[MerError[E], R](
                self._construction.try_clone(), _mer_on_memory[E]
            )
        except mem_err:
            return Effect[MerMultipartStream, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        return MerMultipartStream.open[MerError[E], R](
            c, _mer_on_asgi[E], policy
        )

    def check_validators[
        E: Movable & Deinitable = NoneType
    ](self, validators: ResourceValidators) raises MerError[
        E
    ] -> ValidatorEvaluation:
        """Evaluate RFC 9110 conditional preconditions (`If-Match`, `If-None-Match`,
        `If-Modified-Since`, `If-Unmodified-Since`) via `mer.http.validators`.

        Returns `ValidatorEvaluation` on `Proceed`; raises typed HTTP 304 (`NotModified`)
        or 412 (`PreconditionFailed`) `MerError[E]` on short-circuit.
        """
        if case .some(sc) = self._scope:
            return check_preconditions_scope[E](
                sc, validators, self._payload_alloc
            )
        var maybe_method = _resolve_standard_method_static(self._dummy_method)
        guard case .some(method_static) = maybe_method else:
            raise MerError[E].config(
                String("unsupported HTTP method for dummy check_validators")
            )
        var count = len(self._dummy_headers)
        if count == 0:
            var empty_arr = Array[CAsgiHeaderPair, 1](
                fill=CAsgiHeaderPair.empty()
            )
            var empty_span = Span(empty_arr)[0:0]
            return check_preconditions_raw[E](
                method_static, empty_span, validators, self._payload_alloc
            )
        comptime PAIR_SIZE = size_of[CAsgiHeaderPair]()
        comptime PAIR_ALIGN = align_of[CAsgiHeaderPair]()
        if count > Int.max // PAIR_SIZE:
            raise MerError[E].from_memory(
                MemoryError(MemoryError.ArithmeticOverflow)
            )
        var pairs_alloc: RegionAllocation
        try:
            pairs_alloc = self._payload_alloc.allocate_bytes(
                count * PAIR_SIZE, PAIR_ALIGN
            )
        except err:
            raise MerError[E].from_memory(err)
        var mut_ptr = (
            pairs_alloc.mutable_span()
            .unsafe_ptr()
            .unsafe_bitcast[CAsgiHeaderPair]()
        )
        for i in range(count):
            ref h = self._dummy_headers[i]
            mut_ptr.unsafe_offset(i).unsafe_write(
                CAsgiHeaderPair(
                    CAsgiSlice.from_span(h.name.as_bytes()),
                    CAsgiSlice.from_span(h.value.as_bytes()),
                )
            )
        var ro_ptr = (
            pairs_alloc.as_span().unsafe_ptr().unsafe_bitcast[CAsgiHeaderPair]()
        )
        var pairs_span = Span(unsafe_ptr=ro_ptr, length=count)
        var evaluation = check_preconditions_raw[E](
            method_static, pairs_span, validators, self._payload_alloc
        )
        _ = pairs_alloc^
        return evaluation^

    def last_event_id(
        self, policy: SsePolicy
    ) raises AsgiError -> Optional[String]:
        """Read and validate `Last-Event-ID` via `mer.http.sse.read_sse_cursor_string`.
        """
        if case .some(sc) = self._scope:
            return read_sse_cursor_string(sc, policy, self._payload_alloc)
        _ = policy.to_c()
        var maybe = self.header("last-event-id")
        if case .some(val) = maybe:
            var raw = val.as_bytes()
            if not _is_valid_sse_cursor_bytes(raw):
                raise AsgiError.invalid()
            if len(raw) > policy.cursor_bytes:
                raise AsgiError.output_limit()
            return val.copy()
        return None

    # -----------------------------------------------------------------------
    # Schema JSON Helpers (Delegated to `effect_server_web.json_schema`)
    # -----------------------------------------------------------------------

    def parse_json[
        Codec: ValidatingCodec,
    ](
        self,
        codec: Codec,
        raw: Span[mut=False, UInt8, _],
        parse_policy: ParsePolicy,
        schema_policy: SchemaPolicy,
    ) raises WebError -> Codec.A:
        """Parse and validate raw UTF-8 JSON bytes into a typed schema record inside `self._construction`.
        """
        return parse_json_with_schema(
            codec, raw, parse_policy, self._construction, schema_policy
        )

    def encode_json_response[
        Codec: JsonWritingCodec,
    ](
        self,
        codec: Codec,
        value: Codec.A,
        writer_policy: JsonWriterPolicy,
        status_code: UInt16 = UInt16(200),
    ) raises WebError -> MerResponse:
        """Encode a typed schema record into a zero-copy `MerResponse` inside `self._payload_alloc`.
        """
        return MerResponse.json_schema(
            codec,
            value,
            self._construction,
            self._payload_alloc,
            writer_policy,
            status_code=status_code,
        )

    # -----------------------------------------------------------------------
    # Ergonomic HTML / JSON / Redirect Response Helpers
    # -----------------------------------------------------------------------

    def _resolve_render_max_bytes[
        E: Movable & Deinitable
    ](self, max_bytes: Int, context: StaticString) raises MerError[E] -> Int:
        if max_bytes < 0:
            raise MerError[E].config(
                String(context) + String(" max_bytes must be strictly positive")
            )
        var effective = max_bytes if max_bytes > 0 else self.max_render_bytes
        if effective <= 0:
            raise MerError[E].config(
                String(context) + String(" max_bytes must be strictly positive")
            )
        return effective

    def html[
        Node: HtmlNode,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        node: Node,
        status_code: UInt16 = UInt16(200),
        max_bytes: Int = 0,
    ) raises MerError[E] -> MerResponse:
        """Render any `effect_html.HtmlNode` into a zero-copy `MerResponse` inside `self._payload_alloc`.
        """
        var eff_bytes = self._resolve_render_max_bytes[E](
            max_bytes, StaticString("MerRequest.html")
        )
        var region_alloc: RegionAllocation
        try:
            region_alloc = render_to_allocation(
                node, self._payload_alloc, eff_bytes
            )
        except html_err:
            if html_err.is_memory():
                if case .some(mem_err) = html_err.memory_error():
                    raise MerError[E].from_memory(mem_err)
                raise MerError[E].from_memory(
                    MemoryError(MemoryError.InvalidLayout)
                )
            raise MerError[E].renderer_failed(String(html_err))

        if len(region_alloc) == 0:
            _ = region_alloc^
            return MerResponse.html(AsgiBytes.empty(), status_code=status_code)

        var body: AsgiBytes
        try:
            body = AsgiBytes.from_allocation(self._payload_alloc, region_alloc^)
        except mem_err:
            raise MerError[E].from_memory(mem_err)
        return MerResponse.html(body^, status_code=status_code)

    def html_effect[
        Node: HtmlNode,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](
        self,
        node: Node,
        status_code: UInt16 = UInt16(200),
        max_bytes: Int = 0,
    ) -> Effect[MerResponse, MerError[E], R]:
        """Render any `effect_html.HtmlNode` into an `Effect[MerResponse, MerError[E], R]`."""
        try:
            var resp = self.html[Node, E](
                node, status_code=status_code, max_bytes=max_bytes
            )
            return self.succeed[MerResponse, E, R](resp^)
        except err:
            return self.fail[MerResponse, E, R](err^)

    def json[
        T: MerJsonWritable,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        value: T,
        status_code: UInt16 = UInt16(200),
        max_bytes: Int = 0,
    ) raises MerError[E] -> MerResponse:
        """Encode any `MerJsonWritable` value via `effect.schema.JsonWriter` into a zero-copy JSON `MerResponse`.
        """
        var eff_bytes = self._resolve_render_max_bytes[E](
            max_bytes, StaticString("MerRequest.json")
        )
        return render_writable_json[T, E](
            value,
            self._construction,
            self._payload_alloc,
            eff_bytes,
            status_code=status_code,
        )

    def json_effect[
        T: MerJsonWritable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](
        self,
        value: T,
        status_code: UInt16 = UInt16(200),
        max_bytes: Int = 0,
    ) -> Effect[MerResponse, MerError[E], R]:
        """Encode any `MerJsonWritable` value into an `Effect[MerResponse, MerError[E], R]`."""
        try:
            var resp = self.json[T, E](
                value, status_code=status_code, max_bytes=max_bytes
            )
            return self.succeed[MerResponse, E, R](resp^)
        except err:
            return self.fail[MerResponse, E, R](err^)

    def json_schema[
        Codec: JsonWritingCodec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        codec: Codec,
        value: Codec.A,
        status_code: UInt16 = UInt16(200),
        max_bytes: Int = 0,
    ) raises MerError[E] -> MerResponse:
        """Encode a typed `effect.schema` `JsonWritingCodec` record into a zero-copy JSON `MerResponse`.
        """
        var eff_bytes = self._resolve_render_max_bytes[E](
            max_bytes, StaticString("MerRequest.json_schema")
        )
        var writer_policy = default_web_writer_policy(
            eff_bytes, rfc8259_max_depth_for_bytes(eff_bytes)
        )
        try:
            return self.encode_json_response(
                codec, value, writer_policy, status_code=status_code
            )
        except web_err:
            raise MerError[E].from_web(web_err)

    def redirect(
        self, location: String, status_code: UInt16 = UInt16(303)
    ) -> MerResponse:
        """Build an HTTP redirect `MerResponse` targeting `location` (default 303 See Other).
        """
        return MerResponse.redirect(location, status_code=status_code)

    def see_other(self, location: String) -> MerResponse:
        """Build an HTTP 303 See Other redirect `MerResponse` targeting `location`.
        """
        return self.redirect(location, status_code=UInt16(303))

    # -----------------------------------------------------------------------
    # Pyramid `URLMethodsMixin` Reverse Routing & Redirect Helpers
    # -----------------------------------------------------------------------

    def _build_route_path_with_id[
        E: Movable & Deinitable
    ](
        self,
        route_id: Int,
        pattern: StaticString,
        keys: List[String],
        values: List[String],
        elements: List[String],
        query: List[QueryParam],
        anchor: StringSpan,
    ) raises MerError[E] -> String:
        """Delegate live reverse path encoding to Phase 0A `AsgiRouteTable.build_path`
        in `self._payload_alloc` when mounted; otherwise use pure comptime-verified pattern builder.
        """
        if route_id >= 0:
            if case .some(ref tbl) = self._route_table:
                var n = len(keys)
                var c_params = List[CAsgiParamPair](capacity=n)
                for i in range(n):
                    c_params.append(
                        AsgiRouteParam.from_spans(
                            keys[i].as_bytes(), values[i].as_bytes()
                        )
                    )
                var path_alloc: RegionAllocation
                try:
                    path_alloc = tbl.build_path(
                        UInt32(route_id), Span(c_params), self._payload_alloc
                    )
                except asgi_err:
                    _ = c_params^
                    raise MerError[E].from_asgi(asgi_err)
                _ = c_params^
                var base_path = String("") if len(path_alloc) == 0 else String(
                    StringSpan(unsafe_from_utf8=path_alloc.as_span())
                )
                _ = path_alloc^
                return url_append_elements_query_anchor(
                    base_path, elements, query, anchor
                )
        return url_build_pattern_path_infallible(
            pattern, keys, values, elements, query, anchor
        )

    def _origin_with_overrides(
        self,
        scheme: StringSpan,
        host: StringSpan,
        port: Int,
        app_url: StringSpan,
    ) -> String:
        var req_root_path = String("")
        if case .some(sc) = self._scope:
            req_root_path = sc.root_path_string()
        return resolve_url_origin(
            self.scheme(),
            self.host(),
            req_root_path,
            scheme=scheme,
            host=host,
            port=port,
            app_url=app_url,
        )

    def _merge_matchdict_kv(
        self,
        override_keys: List[String],
        override_values: List[String],
    ) -> Tuple[List[String], List[String]]:
        var cap = len(self._matchdict) + len(override_keys)
        var keys = List[String](capacity=cap)
        var values = List[String](capacity=cap)
        if self._is_live:
            if case .some(sc) = self._scope:
                if case .some(rm) = read_scope_route_match(sc):
                    for i in range(rm.capture_count):
                        if case .some(cap_view) = rm.capture_at(i):
                            _upsert_kv(
                                keys,
                                values,
                                cap_view.name_string(),
                                cap_view.value_string(),
                            )
        for i in range(len(self._matchdict)):
            ref entry = self._matchdict[i]
            _upsert_kv(keys, values, entry.key, entry.value)
        var ov_n = len(override_keys)
        for i in range(ov_n):
            _upsert_kv(keys, values, override_keys[i], override_values[i])
        return (keys^, values^)

    def _route_path_cfg_kv[
        Cfg: MerConfigSpec,
        RouteName: StaticString,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        keys: List[String],
        values: List[String],
        elements: List[String],
        query: List[QueryParam],
        anchor: StringSpan,
    ) raises MerError[E] -> String:
        comptime rid = active_route_index[Cfg.ActionsType, RouteName]()
        comptime pat = active_route_full_pattern[Cfg.ActionsType, RouteName]()
        return self._build_route_path_with_id[E](
            rid, pat, keys, values, elements, query, anchor
        )

    def _current_route_path_table_kv[
        E: Movable & Deinitable = NoneType,
    ](
        self,
        override_keys: List[String],
        override_values: List[String],
        elements: List[String],
        query: List[QueryParam],
        anchor: StringSpan,
    ) raises MerError[E] -> String:
        guard case .some(rid) = self._matched_route_id else:
            raise MerError[E].not_found(
                String("current request has no matched route")
            )
        if not Bool(self._route_table):
            raise MerError[E].config(
                String(
                    "current_route_path requires a mounted AsgiRouteTable (use"
                    " current_route_path_with_cfg or MerRoutes.bind on"
                    " DummyRequest)"
                )
            )
        var merged_keys, merged_values = self._merge_matchdict_kv(
            override_keys, override_values
        )
        return self._build_route_path_with_id[E](
            Int(rid),
            StaticString(""),
            merged_keys,
            merged_values,
            elements,
            query,
            anchor,
        )

    def _current_route_path_cfg_kv[
        Cfg: MerConfigSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        override_keys: List[String],
        override_values: List[String],
        elements: List[String],
        query: List[QueryParam],
        anchor: StringSpan,
    ) raises MerError[E] -> String:
        var merged_keys, merged_values = self._merge_matchdict_kv(
            override_keys, override_values
        )
        if Bool(self._route_table):
            if case .some(rid) = self._matched_route_id:
                return self._build_route_path_with_id[E](
                    Int(rid),
                    StaticString(""),
                    merged_keys,
                    merged_values,
                    elements,
                    query,
                    anchor,
                )

        var target_name = self._matched_route_name.copy()
        var has_name = target_name.byte_length() > 0
        var has_id = False
        var target_id = -1
        if case .some(rid) = self._matched_route_id:
            has_id = True
            target_id = Int(rid)

        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Cfg.ActionsType]()
        var active_idx = 0
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_ROUTE:
                comptime if resolved.is_active(i):
                    var matched = False
                    if has_name:
                        matched = _span_eq_static(
                            target_name.as_bytes(), flat[i].RouteName
                        )
                    elif has_id:
                        matched = active_idx == target_id
                    if matched:
                        comptime pat = active_route_full_pattern[
                            Cfg.ActionsType, flat[i].RouteName
                        ]()
                        return url_build_pattern_path_infallible(
                            pat,
                            merged_keys,
                            merged_values,
                            elements,
                            query,
                            anchor,
                        )
                    active_idx += 1

        raise MerError[E].not_found(
            String("current request has no matched route")
        )

    def _static_path_cfg[
        Cfg: MerConfigSpec,
        Name: StaticString,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        subpath: StringSpan,
        query: List[QueryParam],
        anchor: StringSpan,
    ) raises MerError[E] -> String:
        assert_valid_static_view[Cfg, Name]()
        comptime prefix = active_static_view_prefix[Cfg.ActionsType, Name]()
        return url_join_static_path[E](prefix, subpath, query, anchor)

    def _static_url_cfg[
        Cfg: MerConfigSpec,
        Name: StaticString,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        subpath: StringSpan,
        query: List[QueryParam],
        anchor: StringSpan,
        scheme: StringSpan,
        host: StringSpan,
        port: Int,
        app_url: StringSpan,
    ) raises MerError[E] -> String:
        var rel_or_ext = self._static_path_cfg[Cfg, Name, E](
            subpath, query, anchor
        )
        if url_is_external(StringSpan(rel_or_ext)):
            return rel_or_ext^
        return (
            self._origin_with_overrides(scheme, host, port, app_url)
            + rel_or_ext
        )

    def route_path[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        RouteName: StaticString,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *params: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Compile-time-checked Pyramid `request.route_path` delegating live encoding to Phase 0A `AsgiRouteTable.build_path`.
        """
        comptime _ = cfg
        assert_valid_route_params[Cfg, RouteName, *Ps]()
        var keys = List[String](capacity=len(Ps))
        var values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        return self._route_path_cfg_kv[Cfg, RouteName, E](
            keys, values, elements, query, anchor
        )

    def route_url[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        RouteName: StaticString,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *params: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        scheme: StringSpan = StaticString(""),
        host: StringSpan = StaticString(""),
        port: Int = 0,
        app_url: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Compile-time-checked Pyramid `request.route_url` with exact `scheme`/`host`/`port`/`app_url` overrides.
        """
        comptime _ = cfg
        assert_valid_route_params[Cfg, RouteName, *Ps]()
        var keys = List[String](capacity=len(Ps))
        var values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        var rel = self._route_path_cfg_kv[Cfg, RouteName, E](
            keys, values, elements, query, anchor
        )
        return self._origin_with_overrides(scheme, host, port, app_url) + rel

    def current_route_path[
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *overrides: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Pyramid `request.current_route_path` using the mounted `AsgiRouteTable` and merged matchdict + `*overrides`.
        """
        var ov_keys = List[String](capacity=len(Ps))
        var ov_values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            ov_keys.append(String(Ps[i].Key))
            ov_values.append(overrides[i].param_value_string())
        return self._current_route_path_table_kv[E](
            ov_keys, ov_values, elements, query, anchor
        )

    def current_route_path_with_cfg[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *overrides: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Pyramid `request.current_route_path` supporting both live `AsgiRouteTable` and zero-socket `DummyRequest` via `cfg`.
        """
        comptime _ = cfg
        var ov_keys = List[String](capacity=len(Ps))
        var ov_values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            ov_keys.append(String(Ps[i].Key))
            ov_values.append(overrides[i].param_value_string())
        return self._current_route_path_cfg_kv[Cfg, E](
            ov_keys, ov_values, elements, query, anchor
        )

    def current_route_url[
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *overrides: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        scheme: StringSpan = StaticString(""),
        host: StringSpan = StaticString(""),
        port: Int = 0,
        app_url: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Pyramid `request.current_route_url` using the mounted `AsgiRouteTable` with URL origin overrides.
        """
        var ov_keys = List[String](capacity=len(Ps))
        var ov_values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            ov_keys.append(String(Ps[i].Key))
            ov_values.append(overrides[i].param_value_string())
        var rel = self._current_route_path_table_kv[E](
            ov_keys, ov_values, elements, query, anchor
        )
        return self._origin_with_overrides(scheme, host, port, app_url) + rel

    def current_route_url_with_cfg[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *overrides: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        scheme: StringSpan = StaticString(""),
        host: StringSpan = StaticString(""),
        port: Int = 0,
        app_url: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Pyramid `request.current_route_url` supporting both live `AsgiRouteTable` and zero-socket `DummyRequest` via `cfg`.
        """
        comptime _ = cfg
        var ov_keys = List[String](capacity=len(Ps))
        var ov_values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            ov_keys.append(String(Ps[i].Key))
            ov_values.append(overrides[i].param_value_string())
        var rel = self._current_route_path_cfg_kv[Cfg, E](
            ov_keys, ov_values, elements, query, anchor
        )
        return self._origin_with_overrides(scheme, host, port, app_url) + rel

    def resource_path(
        self,
        traversed: List[String],
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        route_prefix: StringSpan = StaticString(""),
    ) -> String:
        """Pyramid `request.resource_path` automatically stripping `self.virtual_root_path` (VHM).
        """
        return url_build_resource_path(
            traversed,
            self.virtual_root_path,
            elements,
            query,
            anchor,
            route_prefix,
        )

    def resource_url(
        self,
        traversed: List[String],
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        route_prefix: StringSpan = StaticString(""),
        scheme: StringSpan = StaticString(""),
        host: StringSpan = StaticString(""),
        port: Int = 0,
        app_url: StringSpan = StaticString(""),
    ) -> String:
        """Pyramid `request.resource_url` with automatic VHM stripping and URL origin overrides.
        """
        var rel = self.resource_path(
            traversed,
            elements=elements,
            query=query,
            anchor=anchor,
            route_prefix=route_prefix,
        )
        return self._origin_with_overrides(scheme, host, port, app_url) + rel

    def static_path[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        Name: StaticString,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        subpath: StringSpan,
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Compile-time-checked Pyramid `request.static_path` with traversal protection and Vite prefix deduplication.
        """
        comptime _ = cfg
        return self._static_path_cfg[Cfg, Name, E](subpath, query, anchor)

    def static_url[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        Name: StaticString,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        subpath: StringSpan,
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
        scheme: StringSpan = StaticString(""),
        host: StringSpan = StaticString(""),
        port: Int = 0,
        app_url: StringSpan = StaticString(""),
    ) raises MerError[E] -> String:
        """Compile-time-checked Pyramid `request.static_url` with traversal protection and URL origin overrides.
        """
        comptime _ = cfg
        return self._static_url_cfg[Cfg, Name, E](
            subpath, query, anchor, scheme, host, port, app_url
        )

    def redirect_route[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        RouteName: StaticString,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *params: *Ps,
        status_code: UInt16 = UInt16(302),
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> MerResponse:
        """Build a compile-time-checked HTTP redirect `MerResponse` targeting `RouteName`.
        """
        comptime _ = cfg
        assert_valid_route_params[Cfg, RouteName, *Ps]()
        var keys = List[String](capacity=len(Ps))
        var values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        var loc = self._route_path_cfg_kv[Cfg, RouteName, E](
            keys, values, elements, query, anchor
        )
        return self.redirect(loc, status_code=status_code)

    def see_other_route[
        Cfg: MerConfigSpec,
        //,
        cfg: Cfg,
        RouteName: StaticString,
        *Ps: RouteParamSpec,
        E: Movable & Deinitable = NoneType,
    ](
        self,
        *params: *Ps,
        elements: List[String] = List[String](),
        query: List[QueryParam] = List[QueryParam](),
        anchor: StringSpan = StaticString(""),
    ) raises MerError[E] -> MerResponse:
        """Build a compile-time-checked HTTP 303 See Other redirect `MerResponse` targeting `RouteName`.
        """
        comptime _ = cfg
        assert_valid_route_params[Cfg, RouteName, *Ps]()
        var keys = List[String](capacity=len(Ps))
        var values = List[String](capacity=len(Ps))
        comptime for i in range(len(Ps)):
            keys.append(String(Ps[i].Key))
            values.append(params[i].param_value_string())
        var loc = self._route_path_cfg_kv[Cfg, RouteName, E](
            keys, values, elements, query, anchor
        )
        return self.see_other(loc)

    # -----------------------------------------------------------------------
    # Effect Construction & Memory Accessors
    # -----------------------------------------------------------------------

    def construction_memory(ref self) -> ref[self] PreparedMemory:
        """Borrow the consumer `PreparedMemory` backing `Effect` construction for this request.
        """
        return self._construction

    def payload_allocator(ref self) -> ref[self] RegionAllocator:
        """Borrow the consumer `RegionAllocator` backing payload allocations for this request.
        """
        return self._payload_alloc

    @inline(.always)
    def effect_construction[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self) raises MemoryError -> EffectConstruction[MerError[E], R]:
        """Build a typed `EffectConstruction[MerError[E], R]` from this request's memory."""
        return EffectConstruction[MerError[E], R](
            self._construction.try_clone(), _mer_on_memory[E]
        )

    @inline(.always)
    def succeed[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, var value: A) -> Effect[A, MerError[E], R]:
        """Construct a one-shot succeeded `Effect[A, MerError[E], R]` in consumer memory."""
        var c: EffectConstruction[MerError[E], R]
        try:
            c = EffectConstruction[MerError[E], R](
                self._construction.try_clone(), _mer_on_memory[E]
            )
        except mem_err:
            _ = value^
            return Effect[A, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        return Effect[A, MerError[E], R].from_result_once_with_storage(
            c, Outcome[A, MerError[E]].success(value^)
        )

    @inline(.always)
    def fail[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, var err: MerError[E]) -> Effect[A, MerError[E], R]:
        """Construct a one-shot failed `Effect[A, MerError[E], R]` in consumer memory."""
        var c: EffectConstruction[MerError[E], R]
        try:
            c = EffectConstruction[MerError[E], R](
                self._construction.try_clone(), _mer_on_memory[E]
            )
        except mem_err:
            _ = err^
            return Effect[A, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        return Effect[A, MerError[E], R].from_result_once_with_storage(
            c, Outcome[A, MerError[E]].failure(err^)
        )

    @inline(.always)
    def http_error[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](self, var err: HttpError) -> Effect[A, MerError[E], R]:
        """Construct a failed `Effect[A, MerError[E], R]` carrying a typed `HttpError`."""
        return self.fail[A, E, R](MerError[E].http(err^))
