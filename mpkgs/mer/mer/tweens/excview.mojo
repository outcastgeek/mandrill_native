"""Built-in Lossless Pyramid `EXCVIEW` tween (`excview_tween`, `apply_excview_tween`,
`excview_tween_sync`, `excview_tween_effect`, `excview_tween_with_dispatcher`) and safe
default HTTP error recovery (`default_mer_error_recovery`) for `@mpkgs/mer`
(`mer.tweens.excview`).

Strict `Effect[A, E, R]` discipline & Zero Lossy Reconstruction:
- Runs directly on LIVE `mut env: R` (`env.mer_request()`) via `Effect.catch_all_with_storage`
  and `Effect.fold_exit_with_storage` — preserving LIVE `AsgiScope`, CSP nonce,
  `ScopeIdentityGrant`, cookies, headers, matchdict, traversal lineage, and locale!
- Resets ONLY `env.mer_request().response = MerResponseDraft()` before invoking the exception
  view (exact Pyramid 1.9+ semantics) so stale pre-exception response drafts never leak while
  every request attribute stays 100% intact.
- Intercepts ONLY expected `FailureReason[MerError[E]]` failures: `Interrupted`, `Defect`,
  `Refusal`, `ProviderFailure`, and `Finalization` ALWAYS propagate untouched.
- Redacts internal details on HTTP 500 responses while preserving RFC 9110 `Location`,
  `Allow`, `Retry-After`, and `WWW-Authenticate` headers.
"""

from effect import (
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasMemory,
    MemoryError,
    Outcome,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiError
from ..config import (
    HasMerRequest,
    env_effect_construction,
    env_fail,
    env_succeed,
)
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
    MerEnvHandler,
    MerExceptionDispatcher,
    MerExceptionMatch,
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
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
] = def(mut R, var MerError[E]) thin -> Effect[MerResponse, MerError[E], R]

comptime ExceptionViewDispatchFn[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
] = def(Int, mut R, var MerError[E]) thin -> Effect[MerResponse, MerError[E], R]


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
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](mut env: R, var err: MerError[E]) -> Effect[MerResponse, MerError[E], R]:
    """Default effectful `ExceptionResolverFn` recovering `MerError[E]` via `default_mer_error_recovery`.
    """
    return env_succeed[MerResponse, E, R](
        env, default_mer_error_recovery[E, R](err^)
    )


def default_negotiated_exception_response_effect[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    mut req: MerRequest, var err: MerError[E], max_problem_bytes: Int
) -> Effect[MerResponse, MerError[E], R]:
    """RFC 9110 `Accept`-negotiated fallback resolver using an explicit runtime `max_problem_bytes > 0`.

    Enforces `max_problem_bytes > 0` strictly without silent clamping and redacts internal
    error details on HTTP 500 before rendering `application/problem+json` or `text/plain`.
    """
    if max_problem_bytes <= 0:
        _ = err^
        return req.fail[MerResponse, E, R](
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
        return req.succeed[MerResponse, E, R](resp^)
    except asgi_err:
        return req.fail[MerResponse, E, R](MerError[E].from_asgi(asgi_err))


def default_negotiated_exception_resolver[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxProblemBytes: Int,
](mut env: R, var err: MerError[E]) -> Effect[MerResponse, MerError[E], R]:
    """RFC 9110 `Accept`-negotiated fallback resolver delegating to `default_exception_response`.
    """
    comptime assert (
        MaxProblemBytes > 0
    ), "MaxProblemBytes must be strictly positive"
    return default_negotiated_exception_response_effect[E, R](
        env.mer_request(), err^, MaxProblemBytes
    )


def rethrow_exception_resolver[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](mut env: R, var err: MerError[E]) -> Effect[MerResponse, MerError[E], R]:
    """Pass-through `ExceptionResolverFn` re-propagating `err` unchanged (Pyramid re-raise).
    """
    return env_fail[MerResponse, E, R](env, err^)


# ---------------------------------------------------------------------------
# 3. Internal Thin Fold & Live-Env Catch Adapters (Strict Expected-Failure Filtering)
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


def _invoke_live_exception_resolver[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    resolver: ExceptionResolverFn[E, R],
](
    cap: NoneType,
    var err: MerError[E],
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    # Pyramid 1.9+ semantics: reset ONLY response draft while preserving live AsgiScope,
    # CSP nonce, ScopeIdentityGrant, headers, cookies, matchdict, and locale!
    if env.has_request_state():
        env.mer_request().response = MerResponseDraft()
    return resolver(env, err^)


struct _ExcviewDispatchCapture(Movable, UnsafeAuditedCapture):
    """Owned, capture-audited dispatcher tables for lossless live-env `EXCVIEW` resolution.
    """

    var exc_dispatcher: MerExceptionDispatcher
    var url_dispatcher: MerUrlDispatcher
    var max_problem_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerExceptionDispatcher.audit_capture()
        MerUrlDispatcher.audit_capture()

    def __init__(
        out self,
        var exc_dispatcher: MerExceptionDispatcher,
        var url_dispatcher: MerUrlDispatcher,
        max_problem_bytes: Int,
    ):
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


def _invoke_live_excview_dispatch[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    dispatch_view: ExceptionViewDispatchFn[E, R],
](
    cap: _ExcviewDispatchCapture,
    var err: MerError[E],
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    if cap.max_problem_bytes <= 0:
        _ = err^
        return env_fail[MerResponse, E, R](
            env, MerError[E].from_asgi(AsgiError.config())
        )

    # Reset ONLY the response draft (Pyramid 1.9+); live AsgiScope, nonce, identity grant,
    # cookies, headers, matchdict, and locale remain 100% intact on `env.mer_request()`.
    env.mer_request().response = MerResponseDraft()

    var match_res: MerExceptionMatch
    try:
        match_res = cap.exc_dispatcher.match_exception(
            err, env.mer_request(), cap.url_dispatcher
        )
    except asgi_err:
        _ = err^
        return env_fail[MerResponse, E, R](env, MerError[E].from_asgi(asgi_err))

    # 1. Pyramid `append_slash=True` 301 Moved Permanently redirect preserving query string.
    if case .some(ref loc) = match_res.append_slash_redirect:
        _ = err^
        var redir = MerResponse.redirect(
            loc.copy(), status_code=UInt16(301)
        ).set_header(String("location"), loc.copy())
        return env_succeed[MerResponse, E, R](env, redir^)

    # 2. Matched custom exception / notfound / forbidden view on live `mut env`.
    if match_res.matched:
        return dispatch_view(match_res.handler_id, env, err^)

    # 3. Fallback: RFC 9110 `Accept`-negotiated `default_exception_response` (500 redacted).
    return default_negotiated_exception_response_effect[E, R](
        env.mer_request(), err^, cap.max_problem_bytes
    )


# ---------------------------------------------------------------------------
# 4. Built-In Lossless Pyramid `EXCVIEW` Tweens (`MerTweenFn` & Bound Forms)
# ---------------------------------------------------------------------------


def excview_tween_with_sync[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    recover: SyncExceptionRecoveryFn[E],
](mut env: R, next: MerEnvHandler[E, R]) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) applying a pure sync `recover` callback
    ONLY to expected `FailureReason[MerError[E]]` failures (`Interrupted`/`Defect`/`Refusal`
    propagate untouched).
    """
    var eff = next(env)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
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
    R: HasMerRequest & Deinitable,
    recover: SyncExceptionOutcomeFn[E],
](mut env: R, next: MerEnvHandler[E, R]) -> Effect[MerResponse, MerError[E], R]:
    """Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) allowing sync recovery to either produce
    a `MerResponse` OR re-propagate an expected `MerError[E]`.
    """
    var eff = next(env)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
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
    R: HasMerRequest & Deinitable,
    resolver: ExceptionResolverFn[E, R],
](mut env: R, next: MerEnvHandler[E, R]) -> Effect[MerResponse, MerError[E], R]:
    """Lossless Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`) running an effectful
    `ExceptionResolverFn` directly on LIVE `mut env` via `Effect.catch_all_with_storage`
    ONLY on expected `MerError[E]` failures.
    """
    var eff = next(env)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return eff^.catch_all_with_storage[
        NoneType,
        _invoke_live_exception_resolver[E, R, resolver],
    ](c, NoneType())


def excview_tween[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](mut env: R, next: MerEnvHandler[E, R]) -> Effect[MerResponse, MerError[E], R]:
    """Default built-in Pyramid `EXCVIEW` tween (`MerTweenFn[E, R]`)."""
    return excview_tween_with_sync[E, R, default_mer_error_recovery[E, R]](
        env, next
    )


def excview_tween_sync[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    recover: SyncExceptionRecoveryFn[E],
    next: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Compile-time bound sync `EXCVIEW` handler (`MerEnvHandler[E, R]`) wrapping `next`."""
    return excview_tween_with_sync[E, R, recover](env, next)


def excview_tween_effect[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    exc_handler: ExceptionResolverFn[E, R],
    next: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Compile-time bound effectful `EXCVIEW` handler wrapping `next` with `exc_handler`."""
    return excview_tween_with_resolver[E, R, exc_handler](env, next)


def apply_excview_tween[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Next: MerEnvHandler[E, R],
    Resolver: ExceptionResolverFn[E, R] = default_exception_resolver[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Apply Pyramid's lossless `EXCVIEW` tween around `Next` at compile time."""
    return excview_tween_with_resolver[E, R, Resolver](env, Next)


def excview_tween_with_dispatcher[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    dispatch_view: ExceptionViewDispatchFn[E, R],
](
    mut env: R,
    next: MerEnvHandler[E, R],
    exc_dispatcher: MerExceptionDispatcher,
    url_dispatcher: MerUrlDispatcher,
    max_problem_bytes: Int,
) -> Effect[MerResponse, MerError[E], R]:
    """Full lossless Pyramid `EXCVIEW` tween integrating `MerExceptionDispatcher`,
    `append_slash=True` 301 redirect probing against `url_dispatcher`, custom effectful
    exception view dispatch (`dispatch_view`) on LIVE `mut env`, and RFC 9110
    `Accept`-negotiated `default_exception_response` fallback.
    """
    if max_problem_bytes <= 0:
        return env_fail[MerResponse, E, R](
            env, MerError[E].from_asgi(AsgiError.config())
        )
    var eff = next(env)
    var c: EffectConstruction[MerError[E], R]
    var url_copy: MerUrlDispatcher
    try:
        c = env_effect_construction[E, R](env)
        url_copy = _clone_url_dispatcher(url_dispatcher)
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var exc_copy = _clone_exception_dispatcher(exc_dispatcher)
    var cap = _ExcviewDispatchCapture(exc_copy^, url_copy^, max_problem_bytes)
    return eff^.catch_all_with_storage[
        _ExcviewDispatchCapture,
        _invoke_live_excview_dispatch[E, R, dispatch_view],
    ](c, cap^)


struct ExcViewBound[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Next: MerEnvHandler[E, R],
    Resolver: ExceptionResolverFn[E, R] = default_exception_resolver[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level lossless `EXCVIEW` binding around `Next` with explicit `Resolver`.
    """

    comptime Handler: MerEnvHandler[Self.E, Self.R] = apply_excview_tween[
        Self.E, Self.R, Self.Next, Self.Resolver
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(mut env: Self.R) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return apply_excview_tween[Self.E, Self.R, Self.Next, Self.Resolver](
            env
        )
