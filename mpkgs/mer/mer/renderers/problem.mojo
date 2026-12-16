"""RFC 9457 Problem Details renderer (`ProblemJsonRenderer`, renderer name `"problem_json"`) for `@mpkgs/mer`.

Delegates **100% directly** to `HttpError.render_problem_into(alloc, max_bytes)` (`asgi.problem`
/ `effect_server::{HttpProblem, ValidationProblem}`) and `MerResponse.from_http_error(..., as_problem_json=True)`.
Zero hand-concatenated JSON, zero magic byte limits, zero silent clamps.
"""

from effect import RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes, PROBLEM_JSON_CONTENT_TYPE
from ..events import MerRenderGlobals
from ..http import HttpError, MerError, MerResponse
from .registry import MerRenderer


comptime RENDERER_NAME_PROBLEM_JSON: StaticString = StaticString("problem_json")


def render_problem_bytes_direct(
    err: HttpError, alloc: RegionAllocator, max_bytes: Int
) raises MerError[NoneType] -> AsgiBytes:
    """Serialize `HttpError` directly into RFC 9457 `AsgiBytes` via `HttpError.render_problem_into`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("ProblemJsonRenderer max_bytes must be strictly positive")
        )
    try:
        return err.render_problem_into(alloc, max_bytes)
    except asgi_err:
        raise MerError[NoneType].from_asgi(asgi_err)


def render_problem_response(
    err: HttpError, alloc: RegionAllocator, max_bytes: Int
) raises MerError[NoneType] -> MerResponse:
    """Render `HttpError` as an `application/problem+json` `MerResponse` preserving RFC 9110 headers
    (`location`, `allow`, `retry-after`, `www-authenticate`) and bodyless status rules.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("ProblemJsonRenderer max_bytes must be strictly positive")
        )
    try:
        return MerResponse.from_http_error(
            err, alloc, max_bytes, as_problem_json=True
        )
    except asgi_err:
        raise MerError[NoneType].from_asgi(asgi_err)


struct ProblemJsonRenderer(
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"problem_json"` renderer (`application/problem+json`).
    """

    comptime RendererName: StaticString = RENDERER_NAME_PROBLEM_JSON
    comptime Value = HttpError

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def default_content_type(self) -> StaticString:
        return PROBLEM_JSON_CONTENT_TYPE

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        return render_problem_response(value, alloc, max_bytes)
