"""Built-in Pyramid `EXCVIEW` tween (`excview_tween`, `apply_excview_tween`,
`excview_tween_sync`, `excview_tween_effect`, `excview_tween_with_dispatcher`) and safe
default HTTP error recovery (`default_mer_error_recovery`) for `@mpkgs/mer`
(`mer.tweens.excview`).

Strict `Effect[A, E, R]` discipline:
- Intercepts ONLY expected `FailureReason[MerError[E]]` (via `Effect.fold_exit_with_storage`
  for pure sync recovery and `Effect.catch_all_with_storage` for effectful exception views).
- Unclassified runtime failure channels (`Interrupted`, `Defect`, `Refusal`,
  `ProviderFailure`, and `Finalization`) ALWAYS propagate untouched.
- Never leaks internal details on HTTP 500 responses while preserving RFC 9110 `Location`
  (3xx redirects), `Allow` (405), `Retry-After` (429/503), and `WWW-Authenticate` (401).
- Preserves Pyramid 1.9+ `request.response` semantics via an owned, audited
  `MerExceptionRequestSnapshot` (zero raw pointers, zero escaping borrows of `mut req`).
"""

from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import AsgiError
from ..http import (
    HttpError,
    MER_CT_TEXT_PLAIN,
    MerError,
    MerRequest,
    MerResponse,
    MerResponseDraft,
    ValidationErrorEntry,
)
from ..http.response import _mer_on_memory
from ..routing import MerCompiledRoute, MerUrlDispatcher
from ..views import (
    MerExceptionDispatcher,
    MerExceptionMatch,
    MerHandler,
    default_exception_response,
)


# ---------------------------------------------------------------------------
# 1. Canonical Zero-Vtable `thin` Exception Recovery & Resolver Types
# ---------------------------------------------------------------------------

comptime SyncExceptionRecoveryFn[E: Movable & Deinitable] = def(
    var MerError[E]
) thin -> MerResponse

comptime SyncExceptionOutcomeFn[E: Movable & Deinitable] = def(
    var MerError[E]
) thin -> Outcome[MerResponse, MerError[E]]

comptime ExceptionResolverFn[
    E: Movable & Deinitable, R: HasMemory & Deinitable
] = def(mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
    MerResponse, MerError[E], R
]

comptime ExceptionViewDispatchFn[
    E: Movable & Deinitable, R: HasMemory & Deinitable
] = def(Int, mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
    MerResponse, MerError[E], R
]


# ---------------------------------------------------------------------------
# 2. Safe Client-Facing Error Sanitization & `default_mer_error_recovery`
# ---------------------------------------------------------------------------


def _sanitize_http_error_for_client(http_err: HttpError) -> HttpError:
    """Redact internal error details on HTTP 500 while preserving all RFC 9110 metadata.
    """
    if http_err.status_code == UInt16(500):
        var redacted = http_err.copy()
        if len(redacted.title.as_bytes()) == 0:
            redacted.title = StaticString("Internal Server Error")
        redacted.detail = String("")
        redacted.validation_errors = List[ValidationErrorEntry]()
        return redacted^
    return http_err.copy()


def _http_error_to_clean_response(var http_err: HttpError) -> MerResponse:
    """Materialize a clean client-facing `MerResponse` preserving all RFC 9110 headers.
    """
    var resp: MerResponse
    if http_err.is_bodyless():
        resp = MerResponse.empty(http_err.status_code)
    else:
        var msg = (
            http_err.detail.copy() if http_err.detail.byte_length()
            > 0 else String(http_err.title)
        )
        resp = MerResponse.text(
            msg,
            status_code=http_err.status_code,
            content_type=String(MER_CT_TEXT_PLAIN),
        )

    if http_err.location.byte_length() > 0:
        resp = resp^.with_location(http_err.location.copy()).set_header(
            String("location"), http_err.location.copy()
        )
    if http_err.allow_header.byte_length() > 0:
        resp = resp^.set_header(String("allow"), http_err.allow_header.copy())
    if case .some(secs) = http_err.retry_after_secs:
        if secs >= 0:
            resp = resp^.set_header(String("retry-after"), String(secs))
    if http_err.www_authenticate.byte_length() > 0:
        resp = resp^.set_header(
            String("www-authenticate"), http_err.www_authenticate.copy()
        )
    _ = http_err^
    return resp^


def default_mer_error_recovery[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](var err: MerError[E]) -> MerResponse:
    """Convert any expected `MerError[E]` into a safe client-facing `MerResponse`.

    - Preserves HTTP status code and bodyless semantics (1xx/204/205/304).
    - Preserves `Location` (3xx redirects / 201), `Allow` (405), `Retry-After` (429/503),
      and `WWW-Authenticate` (401).
    - Always redacts internal diagnostic details on HTTP 500 responses.
    """
    var http_err = _sanitize_http_error_for_client(err.to_http_error())
    _ = err^
    return _http_error_to_clean_response(http_err^)


def default_exception_resolver[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut req: MerRequest[R], var err: MerError[E], mut env: R) -> Effect[
    MerResponse, MerError[E], R
]:
    """Default effectful `ExceptionResolverFn` recovering `MerError[E]` via `default_mer_error_recovery`.
    """
    return req.succeed[MerResponse, E](default_mer_error_recovery[E, R](err^))


def default_negotiated_exception_response_effect[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    mut req: MerRequest[R], var err: MerError[E], max_problem_bytes: Int
) -> Effect[MerResponse, MerError[E], R]:
    """RFC 9110 `Accept`-negotiated fallback resolver using an explicit runtime `max_problem_bytes > 0`.

    Enforces `max_problem_bytes > 0` strictly without silent clamping and redacts internal
    error details on HTTP 500 before rendering `application/problem+json` or `text/plain`.
    """
    if max_problem_bytes <= 0:
        _ = err^
        return req.fail[MerResponse, E](
            MerError[E].config(
                String("EXCVIEW requires strictly positive max_problem_bytes")
            )
        )
    var safe_http = _sanitize_http_error_for_client(err.to_http_error())
    _ = err^
    var sanitized = MerError[E].http(safe_http^)
    try:
        var resp = default_exception_response(sanitized, req, max_problem_bytes)
        if resp.location.byte_length() > 0 and not resp.has_header("location"):
            var loc = resp.location.copy()
            resp = resp^.set_header(String("location"), loc)
        return req.succeed[MerResponse, E](resp^)
    except asgi_err:
        return req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))


def default_negotiated_exception_resolver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxProblemBytes: Int,
](mut req: MerRequest[R], var err: MerError[E], mut env: R) -> Effect[
    MerResponse, MerError[E], R
]:
    """RFC 9110 `Accept`-negotiated fallback resolver delegating to `default_exception_response`.

    Enforces explicit consumer `MaxProblemBytes > 0` without silent clamping and redacts
    internal error details on HTTP 500 before rendering `application/problem+json` or `text/plain`.
    """
    _ = env
    comptime assert (
        MaxProblemBytes > 0
    ), "MaxProblemBytes must be strictly positive"
    return default_negotiated_exception_response_effect[E, R](
        req, err^, MaxProblemBytes
    )


def rethrow_exception_resolver[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut req: MerRequest[R], var err: MerError[E], mut env: R) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pass-through `ExceptionResolverFn` re-propagating `err` unchanged (Pyramid re-raise).
    """
    return req.fail[MerResponse, E](err^)


# ---------------------------------------------------------------------------
# 3. Owned Audited Request Snapshot (`MerExceptionRequestSnapshot`)
# ---------------------------------------------------------------------------


struct MerExceptionRequestSnapshot(Movable, UnsafeAuditedCapture):
    """Owned, capture-audited request snapshot captured by `excview_tween` after invoking
    `next(req)` so deferred effectful exception views inspect faithful request metadata,
    matched route info, `Accept` header, staged `request.response`, and regional memory
    without capturing any raw pointer or borrowed origin to `mut req`.
    """

    var method: String
    var path: String
    var query_string: String
    var scheme: String
    var host: String
    var matched_route_id: Optional[UInt32]
    var matched_route_name: String
    var accept_header: Optional[String]
    var content_type_header: Optional[String]
    var view_name: String
    var virtual_root_path: String
    var locale_name: String
    var override_renderer: String
    var principal_id: Optional[String]
    var response_draft: MerResponseDraft
    var construction: PreparedMemory
    var payload_alloc: RegionAllocator
    var max_render_bytes: Int
    var max_problem_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()
        MerResponseDraft.audit_capture()

    def __init__(
        out self,
        *,
        method: String,
        path: String,
        query_string: String,
        scheme: String,
        host: String,
        var matched_route_id: Optional[UInt32],
        matched_route_name: String,
        var accept_header: Optional[String],
        var content_type_header: Optional[String],
        view_name: String,
        virtual_root_path: String,
        locale_name: String,
        override_renderer: String,
        var principal_id: Optional[String],
        var response_draft: MerResponseDraft,
        var construction: PreparedMemory,
        var payload_alloc: RegionAllocator,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ):
        self.method = method.copy()
        self.path = path.copy()
        self.query_string = query_string.copy()
        self.scheme = scheme.copy()
        self.host = host.copy()
        self.matched_route_id = matched_route_id^
        self.matched_route_name = matched_route_name.copy()
        self.accept_header = accept_header^
        self.content_type_header = content_type_header^
        self.view_name = view_name.copy()
        self.virtual_root_path = virtual_root_path.copy()
        self.locale_name = locale_name.copy()
        self.override_renderer = override_renderer.copy()
        self.principal_id = principal_id^
        self.response_draft = response_draft^
        self.construction = construction^
        self.payload_alloc = payload_alloc^
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes

    @staticmethod
    def from_request[
        R: HasMemory & Deinitable
    ](req: MerRequest[R]) raises MemoryError -> Self:
        """Capture an owned, audited snapshot of `req`'s metadata and regional handles.
        """
        var c_mem = req.construction_memory().try_clone()
        var p_alloc = req.payload_allocator().try_clone()
        var rid = req.matched_route_id()
        var accept_hdr = req.accept()
        var ct_hdr = req.content_type()
        var pid: Optional[String] = None
        if case .some(ref p) = req.principal_id:
            pid = p.copy()
        return Self(
            method=req.method(),
            path=req.path(),
            query_string=req.query_string(),
            scheme=req.scheme(),
            host=req.host(),
            matched_route_id=rid^,
            matched_route_name=req.matched_route_name(),
            accept_header=accept_hdr^,
            content_type_header=ct_hdr^,
            view_name=req.view_name.copy(),
            virtual_root_path=req.virtual_root_path.copy(),
            locale_name=req.locale_name.copy(),
            override_renderer=req.override_renderer.copy(),
            principal_id=pid^,
            response_draft=req.response.copy(),
            construction=c_mem^,
            payload_alloc=p_alloc^,
            max_render_bytes=req.max_render_bytes,
            max_problem_bytes=req.max_problem_bytes,
        )

    def construction_for[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](self) raises MemoryError -> EffectConstruction[MerError[E], R]:
        """Build a typed `EffectConstruction[MerError[E], R]` from this snapshot's memory.
        """
        return EffectConstruction[MerError[E], R](
            self.construction.try_clone(), _mer_on_memory[E]
        )

    def to_request[
        R: HasMemory & Deinitable
    ](self) raises MemoryError -> MerRequest[R]:
        """Materialize a faithful owned `MerRequest[R]` for deferred exception-view execution.
        """
        var out = MerRequest[R].dummy(
            self.method,
            self.path,
            self.construction,
            self.payload_alloc,
            query_string=self.query_string,
            scheme=self.scheme,
            host=self.host,
        )
        if case .some(rid) = self.matched_route_id:
            out.set_matched_route(rid, self.matched_route_name)
        elif self.matched_route_name.byte_length() > 0:
            out.set_matched_route(UInt32(0), self.matched_route_name)
        if case .some(ref acc) = self.accept_header:
            out.set_dummy_header(String("accept"), acc.copy())
        if case .some(ref ct) = self.content_type_header:
            out.set_dummy_header(String("content-type"), ct.copy())
        out.view_name = self.view_name.copy()
        out.virtual_root_path = self.virtual_root_path.copy()
        out.locale_name = self.locale_name.copy()
        out.override_renderer = self.override_renderer.copy()
        if case .some(ref pid) = self.principal_id:
            out.principal_id = pid.copy()
        out.response = self.response_draft.copy()
        out.max_render_bytes = self.max_render_bytes
        out.max_problem_bytes = self.max_problem_bytes
        return out^


# ---------------------------------------------------------------------------
# 4. Internal Thin Fold & Catch Adapters (Strict Expected-Failure Filtering)
# ---------------------------------------------------------------------------


def _fold_sync_recovery[
    E: Movable & Deinitable,
    recover: SyncExceptionRecoveryFn[E],
](cap: NoneType, var exit: Exit[MerResponse, MerError[E]]) -> Exit[
    MerResponse, MerError[E]
]:
    _ = cap
    var reason: FailureReason[MerError[E]]
    try:
        return Exit[MerResponse, MerError[E]].success(exit^.take())
    except r:
        reason = r^
    var expected: MerError[E]
    try:
        expected = reason^.take_expected()
    except preserved:
        # Strictly propagate Interrupted, Defect, Refusal, ProviderFailure,
        # and Finalization untouched!
        return Exit[MerResponse, MerError[E]].failure(preserved^)
    return Exit[MerResponse, MerError[E]].success(recover(expected^))


def _fold_outcome_recovery[
    E: Movable & Deinitable,
    recover: SyncExceptionOutcomeFn[E],
](cap: NoneType, var exit: Exit[MerResponse, MerError[E]]) -> Exit[
    MerResponse, MerError[E]
]:
    _ = cap
    var reason: FailureReason[MerError[E]]
    try:
        return Exit[MerResponse, MerError[E]].success(exit^.take())
    except r:
        reason = r^
    var expected: MerError[E]
    try:
        expected = reason^.take_expected()
    except preserved:
        return Exit[MerResponse, MerError[E]].failure(preserved^)
    var recovered = recover(expected^)
    try:
        return Exit[MerResponse, MerError[E]].success(recovered^.take())
    except re_err:
        return Exit[MerResponse, MerError[E]].failure(
            FailureReason[MerError[E]].expected(re_err^)
        )


def _invoke_exception_resolver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    resolver: ExceptionResolverFn[E, R],
](
    snapshot: MerExceptionRequestSnapshot,
    var err: MerError[E],
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    var exc_req: MerRequest[R]
    try:
        exc_req = snapshot.to_request[R]()
    except mem_err:
        _ = err^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return resolver(exc_req, err^, env)


struct _ExcviewDispatchCapture(Movable, UnsafeAuditedCapture):
    """Owned, capture-audited state for dispatcher-backed `EXCVIEW` resolution.
    """

    var snapshot: MerExceptionRequestSnapshot
    var exc_dispatcher: MerExceptionDispatcher
    var url_dispatcher: MerUrlDispatcher
    var max_problem_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerExceptionRequestSnapshot.audit_capture()
        MerExceptionDispatcher.audit_capture()
        MerUrlDispatcher.audit_capture()

    def __init__(
        out self,
        var snapshot: MerExceptionRequestSnapshot,
        var exc_dispatcher: MerExceptionDispatcher,
        var url_dispatcher: MerUrlDispatcher,
        max_problem_bytes: Int,
    ):
        self.snapshot = snapshot^
        self.exc_dispatcher = exc_dispatcher^
        self.url_dispatcher = url_dispatcher^
        self.max_problem_bytes = max_problem_bytes


def _clone_exception_dispatcher(
    src: MerExceptionDispatcher,
) -> MerExceptionDispatcher:
    var out = MerExceptionDispatcher()
    for i in range(len(src.entries)):
        out.add_exception_view(src.entries[i].copy())
    return out^


def _clone_url_dispatcher(
    src: MerUrlDispatcher,
) raises MemoryError -> MerUrlDispatcher:
    var routes_copy = List[MerCompiledRoute](capacity=len(src.routes))
    for i in range(len(src.routes)):
        routes_copy.append(src.routes[i].copy())
    var asgi_clone = src.clone_asgi_table()
    return MerUrlDispatcher(routes_copy^, asgi_clone^)


def _invoke_excview_dispatch[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    dispatch_view: ExceptionViewDispatchFn[E, R],
](
    cap: _ExcviewDispatchCapture,
    var err: MerError[E],
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    if cap.max_problem_bytes <= 0:
        var c_bad: EffectConstruction[MerError[E], R]
        try:
            c_bad = cap.snapshot.construction_for[E, R]()
        except mem_err:
            _ = err^
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        _ = err^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c_bad,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].from_asgi(AsgiError.config())
            ),
        )

    var exc_req: MerRequest[R]
    try:
        exc_req = cap.snapshot.to_request[R]()
    except mem_err:
        _ = err^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )

    var match_res: MerExceptionMatch
    try:
        match_res = cap.exc_dispatcher.match_exception(
            err, exc_req, cap.url_dispatcher
        )
    except asgi_err:
        _ = err^
        return exc_req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))

    # 1. Pyramid `append_slash=True` 301 Moved Permanently redirect preserving query string.
    if case .some(ref loc) = match_res.append_slash_redirect:
        _ = err^
        var redir = MerResponse.redirect(
            loc.copy(), status_code=UInt16(301)
        ).set_header(String("location"), loc.copy())
        return exc_req.succeed[MerResponse, E](redir^)

    # 2. Matched custom exception / notfound / forbidden view.
    if match_res.matched:
        return dispatch_view(match_res.handler_id, exc_req, err^, env)

    # 3. Fallback: RFC 9110 `Accept`-negotiated `default_exception_response` (500 redacted).
    var safe_http = _sanitize_http_error_for_client(err.to_http_error())
    _ = err^
    var sanitized = MerError[E].http(safe_http^)
    try:
        var fallback = default_exception_response(
            sanitized, exc_req, cap.max_problem_bytes
        )
        if fallback.location.byte_length() > 0 and not fallback.has_header(
            "location"
        ):
            var loc = fallback.location.copy()
            fallback = fallback^.set_header(String("location"), loc)
        return exc_req.succeed[MerResponse, E](fallback^)
    except asgi_err:
        return exc_req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))


# ---------------------------------------------------------------------------
# 5. Built-In Pyramid `EXCVIEW` Tweens (`MerTweenFn` & Bound `MerHandler` Forms)
# ---------------------------------------------------------------------------


def excview_tween_with_sync[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    recover: SyncExceptionRecoveryFn[E],
](mut req: MerRequest[R], next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) applying a pure sync `recover` callback
    ONLY to expected `FailureReason[MerError[E]]` failures (`Interrupted`/`Defect`/`Refusal`
    propagate untouched).
    """
    var eff = next(req)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E]()
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return eff^.fold_exit_with_storage[
        NoneType,
        MerResponse,
        MerError[E],
        _fold_sync_recovery[E, recover],
    ](c, NoneType())


def excview_tween_with_outcome[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    recover: SyncExceptionOutcomeFn[E],
](mut req: MerRequest[R], next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) allowing sync recovery to either produce
    a `MerResponse` OR re-propagate an expected `MerError[E]` (`Interrupted`/`Defect`/`Refusal`
    always propagate untouched).
    """
    var eff = next(req)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E]()
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return eff^.fold_exit_with_storage[
        NoneType,
        MerResponse,
        MerError[E],
        _fold_outcome_recovery[E, recover],
    ](c, NoneType())


def excview_tween_with_resolver[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    resolver: ExceptionResolverFn[E, R],
](mut req: MerRequest[R], next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) running an effectful `ExceptionResolverFn`
    via `Effect.catch_all_with_storage` ONLY on expected `MerError[E]` failures.

    Unclassified runtime reasons (`Interrupted`, `Defect`, `Refusal`, `ProviderFailure`,
    `Finalization`) bypass `resolver` and propagate untouched.
    """
    var eff = next(req)
    var c: EffectConstruction[MerError[E], R]
    var snapshot: MerExceptionRequestSnapshot
    try:
        c = req.effect_construction[E]()
        snapshot = MerExceptionRequestSnapshot.from_request(req)
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return eff^.catch_all_with_storage[
        MerExceptionRequestSnapshot,
        _invoke_exception_resolver[E, R, resolver],
    ](c, snapshot^)


def excview_tween[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut req: MerRequest[R], next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Default built-in Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`).

    Intercepts ONLY expected `FailureReason[MerError[E]]` failures via `default_mer_error_recovery`
    while letting `Interrupted`, `Defect`, `Refusal`, `ProviderFailure`, and `Finalization`
    propagate untouched.
    """
    return excview_tween_with_sync[E, R, default_mer_error_recovery[E, R]](
        req, next
    )


def excview_tween_sync[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    recover: SyncExceptionRecoveryFn[E],
    next: MerHandler[E, R],
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Compile-time bound sync `EXCVIEW` handler (`MerHandler[E, R]`) wrapping `next` with `recover`.
    """
    return excview_tween_with_sync[E, R, recover](req, next)


def excview_tween_effect[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    exc_handler: ExceptionResolverFn[E, R],
    next: MerHandler[E, R],
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Compile-time bound effectful `EXCVIEW` handler (`MerHandler[E, R]`) wrapping `next` with `exc_handler`.
    """
    return excview_tween_with_resolver[E, R, exc_handler](req, next)


def apply_excview_tween[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Next: MerHandler[E, R],
    Resolver: ExceptionResolverFn[E, R] = default_exception_resolver[E, R],
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Apply Pyramid's `EXCVIEW` tween around `Next` at compile time using `Resolver`
    (defaults to `default_exception_resolver[E, R]`).
    """
    return excview_tween_with_resolver[E, R, Resolver](req, Next)


def excview_tween_with_dispatcher[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    dispatch_view: ExceptionViewDispatchFn[E, R],
](
    mut req: MerRequest[R],
    next: MerHandler[E, R],
    exc_dispatcher: MerExceptionDispatcher,
    url_dispatcher: MerUrlDispatcher,
    max_problem_bytes: Int,
) -> Effect[MerResponse, MerError[E], R]:
    """Full Pyramid `EXCVIEW` tween integrating `MerExceptionDispatcher`, `append_slash=True`
    301 redirect probing against `url_dispatcher`, custom effectful exception view dispatch
    (`dispatch_view`), and RFC 9110 `Accept`-negotiated `default_exception_response` fallback.

    Strictly validates `max_problem_bytes > 0` (zero silent clamps) and intercepts ONLY
    expected `FailureReason[MerError[E]]` failures (`Interrupted`/`Defect`/`Refusal` untouched).
    """
    if max_problem_bytes <= 0:
        return req.fail[MerResponse, E](
            MerError[E].from_asgi(AsgiError.config())
        )
    var eff = next(req)
    var c: EffectConstruction[MerError[E], R]
    var snapshot: MerExceptionRequestSnapshot
    var url_copy: MerUrlDispatcher
    try:
        c = req.effect_construction[E]()
        snapshot = MerExceptionRequestSnapshot.from_request(req)
        url_copy = _clone_url_dispatcher(url_dispatcher)
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var exc_copy = _clone_exception_dispatcher(exc_dispatcher)
    var cap = _ExcviewDispatchCapture(
        snapshot^, exc_copy^, url_copy^, max_problem_bytes
    )
    return eff^.catch_all_with_storage[
        _ExcviewDispatchCapture,
        _invoke_excview_dispatch[E, R, dispatch_view],
    ](c, cap^)


struct ExcViewBound[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Next: MerHandler[E, R],
    Resolver: ExceptionResolverFn[E, R] = default_exception_resolver[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level `EXCVIEW` binding around `Next` with explicit `Resolver`.
    """

    comptime Handler: MerHandler[Self.E, Self.R] = apply_excview_tween[
        Self.E, Self.R, Self.Next, Self.Resolver
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest[Self.R],
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return apply_excview_tween[Self.E, Self.R, Self.Next, Self.Resolver](
            req
        )
