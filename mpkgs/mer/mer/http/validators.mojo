"""RFC 9110 conditional request helpers (`If-Match`, `If-None-Match`, `If-Modified-Since`,
`If-Unmodified-Since`) wrapping `asgi.validators` (`effect_server::ResourceValidators`).

Evaluates conditional headers directly in Rust, stages formatted `ETag` / `Last-Modified`
headers inside the consumer's `RegionAllocator`, and automatically converts `NotModified` /
`PreconditionFailed` outcomes into typed `MerError[E]` HTTP 304 / 412 failures.
"""

from effect import RegionAllocator
from asgi import (
    AsgiConnection,
    AsgiScope,
    CAsgiHeaderPair,
    ConditionalOutcome,
    ResourceValidators,
    ValidatorEvaluation,
    evaluate_validators,
    evaluate_validators_raw,
)
from .errors import HttpError, MerError


# ---------------------------------------------------------------------------
# 1. Runtime-String `ResourceValidators` Constructors
# ---------------------------------------------------------------------------


def validators_missing() -> ResourceValidators:
    """Describe a missing target resource (for `If-Match` / `If-None-Match: *` checks).
    """
    return ResourceValidators.missing()


def validators_from_etag(etag: String) -> ResourceValidators:
    """Describe an existing resource carrying a runtime RFC 9110 `ETag` string.
    """
    return ResourceValidators(True, True, etag.copy(), False, Int64(0))


def validators_from_last_modified(unix_secs: Int64) -> ResourceValidators:
    """Describe an existing resource carrying a Unix timestamp `Last-Modified` validator.
    """
    return ResourceValidators.with_last_modified(unix_secs)


def validators_from_both(etag: String, unix_secs: Int64) -> ResourceValidators:
    """Describe an existing resource carrying both `ETag` and `Last-Modified` validators.
    """
    return ResourceValidators(True, True, etag.copy(), True, unix_secs)


# ---------------------------------------------------------------------------
# 2. Precondition Enforcement Helpers (`Proceed` / 304 / 412)
# ---------------------------------------------------------------------------


def _enforce_conditional_outcome[
    E: Movable & Deinitable = NoneType
](var evaluation: ValidatorEvaluation) raises MerError[
    E
] -> ValidatorEvaluation:
    if evaluation.outcome.is_proceed():
        return evaluation^
    if evaluation.outcome.is_not_modified():
        _ = evaluation^
        raise MerError[E].http(HttpError.not_modified())
    _ = evaluation^
    raise MerError[E].http(HttpError.precondition_failed())


def check_preconditions_scope[
    E: Movable & Deinitable = NoneType
](
    scope: AsgiScope,
    validators: ResourceValidators,
    alloc: RegionAllocator,
) raises MerError[E] -> ValidatorEvaluation:
    """Evaluate RFC 9110 preconditions against `scope`.

    Returns `ValidatorEvaluation` on `ConditionalOutcome.Proceed`; raises
    `MerError[E].http(HttpError.not_modified())` (304) on `NotModified`,
    `MerError[E].http(HttpError.precondition_failed())` (412) on `PreconditionFailed`,
    or `MerError[E].from_asgi(err)` on malformed validators / regional memory refusal.
    """
    var evaluation: ValidatorEvaluation
    try:
        evaluation = evaluate_validators(scope, validators, alloc)
    except err:
        raise MerError[E].from_asgi(err)
    return _enforce_conditional_outcome[E](evaluation^)


def check_preconditions[
    E: Movable & Deinitable = NoneType
](
    conn: AsgiConnection,
    validators: ResourceValidators,
    alloc: RegionAllocator,
) raises MerError[E] -> ValidatorEvaluation:
    """Evaluate RFC 9110 preconditions against `conn`, raising 304 / 412 on short-circuit.
    """
    return check_preconditions_scope[E](conn.scope(), validators, alloc)


def check_preconditions[
    E: Movable & Deinitable = NoneType
](
    scope: AsgiScope,
    validators: ResourceValidators,
    alloc: RegionAllocator,
) raises MerError[E] -> ValidatorEvaluation:
    """Evaluate RFC 9110 preconditions against `scope`, raising 304 / 412 on short-circuit.
    """
    return check_preconditions_scope[E](scope, validators, alloc)


def check_preconditions_raw[
    E: Movable & Deinitable = NoneType
](
    method: StaticString,
    headers: Span[CAsgiHeaderPair, _],
    validators: ResourceValidators,
    alloc: RegionAllocator,
) raises MerError[E] -> ValidatorEvaluation:
    """Evaluate RFC 9110 preconditions against raw `(method, headers)` without a live socket.
    """
    var evaluation: ValidatorEvaluation
    try:
        evaluation = evaluate_validators_raw(method, headers, validators, alloc)
    except err:
        raise MerError[E].from_asgi(err)
    return _enforce_conditional_outcome[E](evaluation^)
