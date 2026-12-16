"""Re-exported `CafeError`, monotonic clock readers, and `MerError[CafeError]` mappers."""

from effect import MemoryError
from asgi import AsgiError, HTTP_DONE, HttpResponseHandle, TokioSleepingClock
from effect_sql import SqlError
from effect_server_identity import IdentityError
from effect_html import HtmlError
from effect_server_web import MaintenanceRejection, RateLimitDecision, WebError
from mer import MerError, MerResponse, mer_on_asgi_error, mer_on_memory_error
from .cafe_error import CafeError


def clock_ms(clk: TokioSleepingClock) -> Int64:
    """Read current monotonic clock milliseconds for cache TTLs."""
    return Int64(clk.now().as_milliseconds())


def clock_us(clk: TokioSleepingClock) -> UInt64:
    """Read current monotonic clock microseconds for operation latency tracking.
    """
    var d = clk.now()
    return d.seconds() * UInt64(1_000_000) + UInt64(
        d.subsec_nanoseconds() // UInt32(1_000)
    )


def mer_cafe_err(err: CafeError) -> MerError[CafeError]:
    return MerError[CafeError].domain(err)


def mer_http_err(
    status: UInt16,
    code: StaticString,
    retry_after_secs: UInt64 = UInt64(0),
) -> MerError[CafeError]:
    return MerError[CafeError].domain(
        CafeError.http(status, code, retry_after_secs)
    )


def on_mer_cafe_mem(err: MemoryError) -> MerError[CafeError]:
    return mer_on_memory_error[CafeError](err)


def on_mer_asgi_err(err: AsgiError) -> MerError[CafeError]:
    return mer_on_asgi_error[CafeError](err)


def on_id_mem(err: MemoryError) -> IdentityError:
    return IdentityError.from_memory(err)


def on_web_mem(err: MemoryError) -> WebError:
    return WebError.memory(err)


def html_err_to_mer(var err: HtmlError) -> MerError[CafeError]:
    return MerError[CafeError].domain(CafeError.from_html(err))


def sql_err_to_mer(cap: Int, var err: SqlError) -> MerError[CafeError]:
    _ = cap
    return MerError[CafeError].domain(CafeError.from_sql(err))


def id_err_to_mer(cap: Int, var err: IdentityError) -> MerError[CafeError]:
    _ = cap
    return MerError[CafeError].domain(CafeError.from_identity(err))


def login_id_err_to_mer(
    cap: Int, var err: IdentityError
) -> MerError[CafeError]:
    _ = cap
    if (
        err.is_unauthorized()
        or err.code == IdentityError.NativeRejected
        or err.http_status == UInt16(401)
    ):
        return mer_http_err(UInt16(401), "invalid_credentials")
    return MerError[CafeError].domain(CafeError.from_identity(err))


def register_id_err_to_mer(
    cap: Int, var err: IdentityError
) -> MerError[CafeError]:
    _ = cap
    if err.code == IdentityError.NativeRejected:
        return mer_http_err(UInt16(400), "registration_rejected")
    if err.code == IdentityError.RecordConflict:
        return mer_http_err(UInt16(409), "account_exists")
    return MerError[CafeError].domain(CafeError.from_identity(err))


def pickup_authz_err_to_mer(
    cap: Int, var err: IdentityError
) -> MerError[CafeError]:
    _ = cap
    if err.is_forbidden() or err.http_status == UInt16(403):
        return mer_http_err(UInt16(403), "orders_write_forbidden")
    return MerError[CafeError].domain(CafeError.from_identity(err))


def web_err_to_mer(var err: WebError) -> MerError[CafeError]:
    return MerError[CafeError].domain(CafeError.from_web(err))


def web_err_to_mer_cap(cap: Int, var err: WebError) -> MerError[CafeError]:
    _ = cap
    return MerError[CafeError].domain(CafeError.from_web(err))


def on_mer_maint_rejected(rej: MaintenanceRejection) -> MerError[CafeError]:
    return MerError[CafeError].domain(CafeError.from_maintenance(rej))


def on_mer_rate_denied(dec: RateLimitDecision) -> MerError[CafeError]:
    return MerError[CafeError].domain(CafeError.from_rate_limit(dec))


def drop_http_done_committed(
    cap: Int, var done: HttpResponseHandle[HTTP_DONE, False, True]
) -> MerResponse:
    """Retire a completed linear `HttpResponseHandle[HTTP_DONE]` as `already_committed`.
    """
    _ = cap
    _ = done^
    return MerResponse.already_committed()


def unit_to_committed(cap: Int, var ignored: NoneType) -> MerResponse:
    """Adapt a direct-commit `Effect[NoneType, ...]` into `MerResponse.already_committed()`.
    """
    _ = cap
    _ = ignored
    return MerResponse.already_committed()
