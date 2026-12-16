"""Pyramid exception views (`add_exception_view`, `add_notfound_view(append_slash=True)`,
`add_forbidden_view`) and RFC 9457 / plain-text default exception responses for `@mpkgs/mer`
(`mer.views.exceptions`).

Implements:
- Exact Pyramid `append_slash=True` on 404 NotFound: probes `url_dispatcher.dispatch_request`
  for `req.path() + "/"` (when path does not already end in `/`) and emits a `301 Moved
  Permanently` redirect preserving the query string (`path + "/?" + query_string`).
- Deterministic exception specificity ranking:
  `EXC_MATCH_STATUS_CODE` > `EXC_MATCH_NOT_FOUND`/`EXC_MATCH_FORBIDDEN`/`EXC_MATCH_DOMAIN` >
  `EXC_MATCH_HTTP_4XX`/`EXC_MATCH_HTTP_5XX` > `EXC_MATCH_ANY`, tie-broken by explicit
  `route_name` and negotiated `accept` (delegated 100% to `asgi.negotiation`).
- `default_exception_response`: negotiates `text/plain` vs `application/problem+json` /
  `application/json` via `asgi.negotiation` and delegates RFC 9457 Problem serialization
  100% directly to `MerResponse.from_http_error` / `HttpError.render_problem_into`.
"""

from std.collections import Array
from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiError, CAsgiMediaOffer, MediaOffer
from ..config import (
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_NOTFOUND_VIEW,
    ACT_FLAG_APPEND_SLASH,
    MerActionSpec,
    MerConfigSpec,
    resolve_conflicts,
    validate_committed_config,
)
from ..http import MerError, MerRequest, MerResponse
from ..routing import MerUrlDispatcher
from .predicates import negotiate_request_accept


# ---------------------------------------------------------------------------
# 1. Exception Match Kinds & Specificity Ranks
# ---------------------------------------------------------------------------

comptime EXC_MATCH_ANY: Int = 0
comptime EXC_MATCH_NOT_FOUND: Int = 1
comptime EXC_MATCH_FORBIDDEN: Int = 2
comptime EXC_MATCH_STATUS_CODE: Int = 3
comptime EXC_MATCH_HTTP_4XX: Int = 4
comptime EXC_MATCH_HTTP_5XX: Int = 5
comptime EXC_MATCH_DOMAIN: Int = 6

# Deterministic exception specificity hierarchy (higher rank = more specific).
comptime _EXC_RANK_NONE: Int = 0
comptime _EXC_RANK_ANY: Int = 1
comptime _EXC_RANK_CLASS: Int = 2
comptime _EXC_RANK_KIND: Int = 3
comptime _EXC_RANK_STATUS: Int = 4


# ---------------------------------------------------------------------------
# 2. Exception Match Result (`MerExceptionMatch`)
# ---------------------------------------------------------------------------


struct MerExceptionMatch(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Result of `MerExceptionDispatcher.match_exception`."""

    var matched: Bool
    var handler_id: Int
    var append_slash_redirect: Optional[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        matched: Bool,
        handler_id: Int,
        var append_slash_redirect: Optional[String] = None,
    ):
        self.matched = matched
        self.handler_id = handler_id
        self.append_slash_redirect = append_slash_redirect^

    def __init__(out self, *, copy: Self):
        self.matched = copy.matched
        self.handler_id = copy.handler_id
        var redir: Optional[String] = None
        if case .some(ref loc) = copy.append_slash_redirect:
            redir = loc.copy()
        self.append_slash_redirect = redir^

    @staticmethod
    def hit(handler_id: Int) -> Self:
        return Self(True, handler_id, None)

    @staticmethod
    def redirect(location: String) -> Self:
        return Self(True, -1, Optional[String](location.copy()))

    @staticmethod
    def miss() -> Self:
        return Self(False, -1, None)

    def is_append_slash_redirect(self) -> Bool:
        return Bool(self.append_slash_redirect)

    def redirect_response(
        self, status_code: UInt16 = UInt16(301)
    ) -> Optional[MerResponse]:
        """Materialize a `301 Moved Permanently` (or custom status) redirect `MerResponse` if present.
        """
        if case .some(ref loc) = self.append_slash_redirect:
            return MerResponse.redirect(loc.copy(), status_code=status_code)
        return None

    def __eq__(self, other: Self) -> Bool:
        if self.matched != other.matched or self.handler_id != other.handler_id:
            return False
        if case .some(ref left_loc) = self.append_slash_redirect:
            if case .some(ref right_loc) = other.append_slash_redirect:
                return left_loc == right_loc
            return False
        return not Bool(other.append_slash_redirect)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerExceptionMatch(matched=",
            self.matched,
            ", handler_id=",
            self.handler_id,
        )
        if case .some(ref loc) = self.append_slash_redirect:
            writer.write(", redirect=", loc)
        writer.write(")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Registered Exception View Entry (`MerExceptionViewEntry`)
# ---------------------------------------------------------------------------


struct MerExceptionViewEntry(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """One registered exception, notfound, or forbidden view entry."""

    var handler_id: Int
    var kind: Int
    var status_code: UInt16
    var route_name: String
    var accept: String
    var append_slash: Bool
    var renderer: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        handler_id: Int,
        kind: Int,
        status_code: UInt16 = UInt16(0),
        route_name: String = String(""),
        accept: String = String(""),
        append_slash: Bool = False,
        renderer: String = String(""),
    ):
        self.handler_id = handler_id
        self.kind = kind
        self.status_code = status_code
        self.route_name = route_name.copy()
        self.accept = accept.copy()
        self.append_slash = append_slash
        self.renderer = renderer.copy()

    def __init__(out self, *, copy: Self):
        self.handler_id = copy.handler_id
        self.kind = copy.kind
        self.status_code = copy.status_code
        self.route_name = copy.route_name.copy()
        self.accept = copy.accept.copy()
        self.append_slash = copy.append_slash
        self.renderer = copy.renderer.copy()

    @staticmethod
    def not_found(
        handler_id: Int,
        append_slash: Bool = False,
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_NOT_FOUND,
            status_code=UInt16(404),
            accept=accept,
            append_slash=append_slash,
            renderer=renderer,
        )

    @staticmethod
    def forbidden(
        handler_id: Int,
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_FORBIDDEN,
            status_code=UInt16(403),
            accept=accept,
            renderer=renderer,
        )

    @staticmethod
    def for_status(
        handler_id: Int,
        status_code: UInt16,
        route_name: String = String(""),
        accept: String = String(""),
        append_slash: Bool = False,
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_STATUS_CODE,
            status_code=status_code,
            route_name=route_name,
            accept=accept,
            append_slash=append_slash,
            renderer=renderer,
        )

    @staticmethod
    def http_4xx(
        handler_id: Int,
        route_name: String = String(""),
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_HTTP_4XX,
            route_name=route_name,
            accept=accept,
            renderer=renderer,
        )

    @staticmethod
    def http_5xx(
        handler_id: Int,
        route_name: String = String(""),
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_HTTP_5XX,
            route_name=route_name,
            accept=accept,
            renderer=renderer,
        )

    @staticmethod
    def domain(
        handler_id: Int,
        route_name: String = String(""),
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_DOMAIN,
            route_name=route_name,
            accept=accept,
            renderer=renderer,
        )

    @staticmethod
    def catch_all(
        handler_id: Int,
        route_name: String = String(""),
        accept: String = String(""),
        renderer: String = String(""),
    ) -> Self:
        return Self(
            handler_id=handler_id,
            kind=EXC_MATCH_ANY,
            route_name=route_name,
            accept=accept,
            renderer=renderer,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.handler_id == other.handler_id
            and self.kind == other.kind
            and self.status_code == other.status_code
            and self.route_name == other.route_name
            and self.accept == other.accept
            and self.append_slash == other.append_slash
            and self.renderer == other.renderer
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerExceptionViewEntry(handler_id=",
            self.handler_id,
            ", kind=",
            self.kind,
            ", status=",
            self.status_code,
            ", append_slash=",
            self.append_slash,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 4. Default RFC 9457 / Plain-Text Exception Response (`default_exception_response`)
# ---------------------------------------------------------------------------


def default_exception_response[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    err: MerError[E],
    req: MerRequest[R],
    max_problem_bytes: Int,
) raises AsgiError -> MerResponse:
    """Produce a safe default `MerResponse` for `err` using RFC 9110 `Accept` negotiation.

    - Strictly validates `max_problem_bytes > 0` (zero silent clamps).
    - Delegates `Accept` negotiation 100% directly to `asgi.negotiation`: when the client
      prefers `application/problem+json` or `application/json` (and the status is 4xx/5xx),
      serializes RFC 9457 `application/problem+json` via `MerResponse.from_http_error` ->
      `HttpError.render_problem_into` inside `req.payload_allocator()`.
    - Otherwise returns a clean `text/plain; charset=utf-8` (or bodyless) `MerResponse`.
    """
    if max_problem_bytes <= 0:
        raise AsgiError.config()

    var http_err = err.to_http_error()
    var use_problem_json = False

    if http_err.is_client_error() or http_err.is_server_error():
        var offers: Array[CAsgiMediaOffer, 3] = [
            MediaOffer.from_static("text/plain"),
            MediaOffer.from_static("application/problem+json"),
            MediaOffer.from_static("application/json"),
        ]
        try:
            var selected = negotiate_request_accept(req, Span(offers))
            if case .some(idx) = selected:
                use_problem_json = idx == 1 or idx == 2
        except:
            use_problem_json = False

    return MerResponse.from_http_error(
        http_err,
        req.payload_allocator(),
        max_problem_bytes,
        as_problem_json=use_problem_json,
    )


# ---------------------------------------------------------------------------
# 5. Internal Matching & Specificity Helpers
# ---------------------------------------------------------------------------


def _entry_rank_for_error[
    E: Movable & Deinitable
](entry: MerExceptionViewEntry, err: MerError[E], status: UInt16) -> Int:
    if entry.kind == EXC_MATCH_STATUS_CODE:
        if entry.status_code == status:
            return _EXC_RANK_STATUS
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_NOT_FOUND:
        if err.is_not_found():
            return _EXC_RANK_KIND
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_FORBIDDEN:
        if err.is_forbidden():
            return _EXC_RANK_KIND
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_DOMAIN:
        if err.is_domain():
            return _EXC_RANK_KIND
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_HTTP_4XX:
        if status >= UInt16(400) and status < UInt16(500):
            return _EXC_RANK_CLASS
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_HTTP_5XX:
        if status >= UInt16(500) and status < UInt16(600):
            return _EXC_RANK_CLASS
        return _EXC_RANK_NONE
    if entry.kind == EXC_MATCH_ANY:
        return _EXC_RANK_ANY
    return _EXC_RANK_NONE


def _is_more_specific(
    rank: Int,
    route_spec: Int,
    accept_spec: Int,
    best_rank: Int,
    best_route_spec: Int,
    best_accept_spec: Int,
) -> Bool:
    if rank != best_rank:
        return rank > best_rank
    if route_spec != best_route_spec:
        return route_spec > best_route_spec
    return accept_spec > best_accept_spec


def _accept_matches_entry[
    R: HasMemory & Deinitable
](req: MerRequest[R], accept: String) raises AsgiError -> Bool:
    if accept.byte_length() == 0:
        return True
    var offer = MediaOffer.from_spans(
        accept.as_bytes(), StaticString("").as_bytes()
    )
    var offers = Array[CAsgiMediaOffer, 1](fill=offer)
    var selected = negotiate_request_accept(req, Span(offers))
    _ = accept.byte_length()
    return Bool(selected)


# ---------------------------------------------------------------------------
# 6. Pyramid Exception Dispatcher (`MerExceptionDispatcher`)
# ---------------------------------------------------------------------------


struct MerExceptionDispatcher(Movable, UnsafeAuditedCapture):
    """Matches failed `MerError[E]` values against registered exception, notfound, and
    forbidden views with Pyramid `append_slash=True` redirect and RFC 9457 fallback.
    """

    var entries: List[MerExceptionViewEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerExceptionViewEntry.audit_capture()

    def __init__(out self):
        self.entries = List[MerExceptionViewEntry]()

    def add_exception_view(mut self, var entry: MerExceptionViewEntry):
        """Register an exception view entry."""
        self.entries.append(entry^)

    def add_notfound_view(
        mut self,
        handler_id: Int,
        append_slash: Bool = False,
        accept: String = String(""),
        renderer: String = String(""),
    ):
        """Register a Pyramid `add_notfound_view` entry (with optional `append_slash=True`).
        """
        self.entries.append(
            MerExceptionViewEntry.not_found(
                handler_id,
                append_slash=append_slash,
                accept=accept,
                renderer=renderer,
            )
        )

    def add_forbidden_view(
        mut self,
        handler_id: Int,
        accept: String = String(""),
        renderer: String = String(""),
    ):
        """Register a Pyramid `add_forbidden_view` entry."""
        self.entries.append(
            MerExceptionViewEntry.forbidden(
                handler_id, accept=accept, renderer=renderer
            )
        )

    @staticmethod
    def from_config[Cfg: MerConfigSpec]() -> Self:
        """Populate exception, notfound, and forbidden entries from a validated `MerConfigSpec`.
        """
        validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Cfg.ActionsType]()
        var disp = Self()
        var next_id = 0
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_NOTFOUND_VIEW:
                comptime if resolved.is_active(i):
                    disp.add_notfound_view(
                        handler_id=next_id,
                        append_slash=(flat[i].Flags & ACT_FLAG_APPEND_SLASH)
                        != UInt32(0),
                        accept=String(flat[i].Accept),
                        renderer=String(flat[i].RendererName),
                    )
                    next_id += 1
            elif flat[i].Kind == ACTION_FORBIDDEN_VIEW:
                comptime if resolved.is_active(i):
                    disp.add_forbidden_view(
                        handler_id=next_id,
                        accept=String(flat[i].Accept),
                        renderer=String(flat[i].RendererName),
                    )
                    next_id += 1
            elif flat[i].Kind == ACTION_EXCEPTION_VIEW:
                comptime if resolved.is_active(i):
                    disp.add_exception_view(
                        MerExceptionViewEntry.catch_all(
                            handler_id=next_id,
                            route_name=String(flat[i].RouteName),
                            accept=String(flat[i].Accept),
                            renderer=String(flat[i].RendererName),
                        )
                    )
                    next_id += 1
        return disp^

    def entry_count(self) -> Int:
        return len(self.entries)

    def match_exception[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](
        self,
        err: MerError[E],
        req: MerRequest[R],
        url_dispatcher: MerUrlDispatcher,
    ) raises AsgiError -> MerExceptionMatch:
        """Select the most specific exception view matching `err` on `req`, applying Pyramid's
        `append_slash=True` route probe via `url_dispatcher.dispatch_request` on 404 NotFound.
        """
        var http_err = err.to_http_error()
        var status = http_err.status_code
        var req_route = req.matched_route_name()

        var found = False
        var best_handler_id = -1
        var best_rank = _EXC_RANK_NONE
        var best_route_spec = 0
        var best_accept_spec = 0
        var best_append_slash = False

        for i in range(len(self.entries)):
            ref entry = self.entries[i]
            var rank = _entry_rank_for_error(entry, err, status)
            if rank == _EXC_RANK_NONE:
                continue

            var route_spec = 0
            if entry.route_name.byte_length() > 0:
                if entry.route_name != req_route:
                    continue
                route_spec = 1

            var accept_spec = 0
            if entry.accept.byte_length() > 0:
                if not _accept_matches_entry(req, entry.accept):
                    continue
                accept_spec = 1

            if (not found) or _is_more_specific(
                rank,
                route_spec,
                accept_spec,
                best_rank,
                best_route_spec,
                best_accept_spec,
            ):
                found = True
                best_handler_id = entry.handler_id
                best_rank = rank
                best_route_spec = route_spec
                best_accept_spec = accept_spec
                best_append_slash = entry.append_slash

        if found and best_append_slash and err.is_not_found():
            var path = req.path()
            var pb = path.as_bytes()
            var ends_with_slash = len(pb) > 0 and pb[len(pb) - 1] == UInt8(
                ord("/")
            )
            if not ends_with_slash:
                var slash_path = path + String("/")
                var probe_req: MerRequest[R]
                try:
                    probe_req = MerRequest[R].dummy(
                        req.method(),
                        slash_path,
                        req.construction_memory(),
                        req.payload_allocator(),
                        query_string=req.query_string(),
                        scheme=req.scheme(),
                        host=req.host(),
                    )
                except mem_err:
                    raise AsgiError.from_memory(mem_err)
                var probe_match = url_dispatcher.dispatch_request(probe_req)
                _ = probe_req^
                if probe_match.matched and (
                    req_route.byte_length() == 0
                    or probe_match.route_name != req_route
                ):
                    var location = slash_path.copy()
                    var qs = req.query_string()
                    if qs.byte_length() > 0:
                        location += String("?")
                        location += qs
                    return MerExceptionMatch.redirect(location)

        if found:
            return MerExceptionMatch.hit(best_handler_id)
        return MerExceptionMatch.miss()

    def match_exception_without_routes[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](
        self, err: MerError[E], req: MerRequest[R]
    ) raises AsgiError -> MerExceptionMatch:
        """Match `err` against registered exception views without an `append_slash` route table.
        """
        var empty_disp = MerUrlDispatcher.empty()
        var res = self.match_exception(err, req, empty_disp)
        _ = empty_disp^
        return res^

    def resolve_exception_response[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
    ](
        self,
        err: MerError[E],
        req: MerRequest[R],
        url_dispatcher: MerUrlDispatcher,
        max_problem_bytes: Int,
    ) raises AsgiError -> Tuple[MerExceptionMatch, Optional[MerResponse]]:
        """Match `err` and materialize either a `301` `append_slash` redirect or a default
        RFC 9457 / plain-text `MerResponse` fallback when no custom exception handler matched.
        """
        var match_res = self.match_exception(err, req, url_dispatcher)
        if case .some(ref loc) = match_res.append_slash_redirect:
            var redir = MerResponse.redirect(
                loc.copy(), status_code=UInt16(301)
            )
            return (match_res^, Optional[MerResponse](redir^))
        if match_res.matched:
            return (match_res^, None)
        var fallback = default_exception_response(err, req, max_problem_bytes)
        return (match_res^, Optional[MerResponse](fallback^))
