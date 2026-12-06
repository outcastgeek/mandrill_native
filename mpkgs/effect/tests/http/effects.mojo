"""Public HTTP Effect acquisition, scoped response use, decoding and retirement."""
from std.sys import size_of
from std.testing import assert_equal, assert_true, assert_false
from effect.http.transport import HasHttpTransport, check_http_transport
from effect.http.construction import (
    FetchFailure,
    HttpResponseContext,
    http_request,
)
from effect.http.scoped import request, with_response, fetch_text
from effect.http.response import HttpResponse, text
from effect.http.memory import HttpResponseMemory, HttpResponseMemoryCapacity
from effect.http.headers import (
    HttpHeadersMemory,
    HttpHeadersCapacity,
    HttpHeaders,
    _HeaderCell,
)
from effect.http.request import (
    HttpRequestMemory,
    HttpRequestMemoryCapacity,
    HttpRequest,
    HttpMethod,
    HttpStatus,
)
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyMemoryCapacity,
    HttpBodyText,
)
from effect.encoding.bytes import ByteBuffer
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import HasMemory, Effect, EffectConstruction
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Finalization,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.core.defect import (
    PreparedPanicPool,
    PreparedPanicConfig,
    PanicMessageOverflow,
    PreparedUtf8DiagnosticPool,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    Region,
    RegionKey,
    MemoryError,
)
from effect.scope.shared import SharedScope
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.memory.frames import RunFrames
from effect.scope.owner import ResourceValue, PrimaryOutcome
from effect.runtime.poll import RunContext
from effects_support import Facts, Body, Transport, run, success, expected


@fieldwise_init
struct Environment(HasHttpTransport, HasMemory, UnsafeAuditedCapture):
    comptime Transport = Transport
    var frames: PreparedMemory
    var provider: Transport

    @staticmethod
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[Transport]()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def http_transport(ref self) -> ref[self] Transport:
        return self.provider


@fieldwise_init
struct Mapper(Movable, UnsafeAuditedCapture, def(var FetchFailure) -> Int):
    var facts: SharedSlot[Facts]

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Facts]]()

    def __call__(self, var error: FetchFailure) -> Int:
        _ = self.facts._unsafe_mut_pointer()[].maps.fetch_add(1)
        if error.kind() == FetchFailure.Memory:
            var memory = error.memory_error()
            self.facts._unsafe_mut_pointer()[].error_code.store(
                Int64(memory.value().code)
            )
            self.facts._unsafe_mut_pointer()[].requested.store(
                Int64(memory.value().requested)
            )
            self.facts._unsafe_mut_pointer()[].available.store(
                Int64(memory.value().available)
            )
            return -2000 - memory.value().code
        if error.kind() == FetchFailure.Http:
            return -4000 - Int(error.status().value().code)
        self.facts._unsafe_mut_pointer()[].error_code.store(
            Int64(
                error.with_defect(
                    lambda (value: Defect) -> Int: value.code
                ).or_else(-1)
            )
        )
        return -3000 if error.kind() == FetchFailure.Transport else -5000


def capacity(error: MemoryError) -> Int:
    return -1000 - error.code


def accept(status: HttpStatus) -> Bool:
    return status.is_success()


struct HeaderCells:
    pass


struct UrlCells:
    pass


struct MethodCells:
    pass


struct RequestBodyCells:
    pass


def setup(
    plan: MemoryPlan, mode: Int = 0, status: Int = 200, responses: Int = 4
) raises -> Tuple[
    Environment,
    EffectConstruction[Int, Environment],
    HttpResponseContext[Int],
    HttpRequestMemory,
    SharedSlot[Facts],
]:
    var frames = PreparedMemory(512, 16384)
    var recipes = PreparedMemory(128, 16384)
    var facts = frames.reserve[Facts]().initialize(Facts()).share()
    var provider = Transport(
        facts.try_clone(), mode, status, PreparedMemory(0, 128)
    )
    var environment = Environment(frames.try_clone(), provider^)
    var construction = EffectConstruction[Int, Environment](recipes^, capacity)
    var headers = HttpHeadersMemory.prepare(
        Region[HeaderCells](
            RegionKey[HeaderCells](), 4, size_of[_HeaderCell]()
        ),
        PreparedMemory(4, 256),
        frames,
        HttpHeadersCapacity(4, 4, 8, 8),
    )
    var bodies = HttpBodyMemory.prepare(plan, HttpBodyMemoryCapacity(4, 8))
    var panics = PreparedPanicPool.prepare(
        plan, PreparedPanicConfig(32, 64, PanicMessageOverflow.Utf8Prefix)
    )
    var utf8 = PreparedUtf8DiagnosticPool.prepare(plan, 8)
    var response_memory = HttpResponseMemory.prepare(
        plan,
        HttpResponseMemoryCapacity(responses, 2, 8, 8),
        headers,
        panics,
        utf8,
        bodies,
    )
    var pool = PreparedCleanupPool[Int].prepare(plan, 16, 4)
    var cleanup = PreparedCleanupConfig[Int].new(
        pool^, PreparedMemory(16, 4096)
    )
    var native_cleanup = PreparedCleanupConfig[Defect].new(
        PreparedCleanupPool[Defect].prepare(plan, 16, 4),
        PreparedMemory(16, 4096),
    )
    var response = HttpResponseContext[Int](
        cleanup^, native_cleanup^, response_memory^
    )
    var requests = HttpRequestMemory.prepare(
        Region[UrlCells](RegionKey[UrlCells](), 4, size_of[ByteBuffer]()),
        Region[MethodCells](RegionKey[MethodCells](), 2, size_of[ByteBuffer]()),
        Region[RequestBodyCells](
            RegionKey[RequestBodyCells](), 4, size_of[ByteBuffer]()
        ),
        PreparedMemory(10, 128),
        frames,
        HttpRequestMemoryCapacity(4, 64, 2, 8, 4, 8),
    )
    return (environment^, construction^, response^, requests^, facts^)


def make_execution[
    E: Movable & Deinitable
](
    plan: MemoryPlan, cleanup: PreparedCleanupConfig[E]
) raises MemoryError -> PreparedScopedExecution[E]:
    var scopes = PreparedScopePool[E].prepare(
        plan, 1, PreparedScopeLimits(1, 0), PreparedMemory(16, 16384)
    )
    scopes = scopes^.with_cleanup(cleanup.try_clone())
    var frames = RunFrames(
        PreparedMemory(128, 16384), PreparedMemory(128, 16384)
    )
    return PreparedScopedExecution[E].try_new(scopes, frames)


def make_request(memory: HttpRequestMemory) raises MemoryError -> HttpRequest:
    var data: Array[UInt8, 2] = [7, 11]
    return memory.request_with_body(
        "https://example.test/item",
        HttpMethod.post(),
        HttpHeaders(),
        Span(data).as_imm(),
    )


def close_owned(var response: HttpResponse[Body, Int]) raises:
    var closing = response^.close()
    var context = RunContext()
    while True:
        if case .some(var outcome) = closing.poll(context):
            _ = success(outcome^)
            return


def raw_acquisition_is_cold_and_reusable() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(
        plan, 0, 418
    )
    var program = Effect[
        HttpResponse[Body, Int], Int, Environment
    ].http_request[Mapper](
        construction,
        response,
        make_request(requests),
        Mapper(facts.try_clone()),
    )
    assert_equal(facts.value().sends.load(), 0)
    for _ in range(2):
        var acquired = success(run(program, environment))
        assert_equal(acquired.status.code, UInt16(418))
        close_owned(acquired^)
    assert_equal(facts.value().sends.load(), 2)
    assert_equal(facts.value().reads.load(), 0)
    assert_equal(facts.value().aborts.load(), 2)
    assert_equal(facts.value().closes.load(), 2)
    assert_equal(facts.value().close_mask.load(), 1)
    assert_equal(facts.value().maps.load(), 0)
    assert_equal(facts.value().wrong_input.load(), 0)


def scoped_request_then_text() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(plan)
    var scope = SharedScope[Int].prepare(environment.frames, 1)
    var program = request[Int, Environment, type_of(accept), Mapper](
        construction,
        response,
        scope,
        make_request(requests),
        accept,
        Mapper(facts.try_clone()),
    )
    assert_equal(facts.value().sends.load(), 0)
    var acquired = success(run(program, environment))
    var status = acquired.with_value(
        lambda (value: HttpResponse[Body, Int]) -> Int: Int(value.status.code)
    )
    assert_equal(status.or_else(-1), 200)
    var reading = text[Body, Int, Environment, Mapper](
        construction, acquired, Mapper(facts.try_clone())
    )
    var body = success(run(reading, environment))
    assert_equal(body.as_str(), "ok")
    assert_equal(facts.value().reads.load(), 1)
    assert_equal(facts.value().closes.load(), 0)
    scope.begin_close(PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    assert_false(acquired.is_open())
    assert_equal(facts.value().closes.load(), 1)
    assert_equal(facts.value().close_mask.load(), 1)
    assert_equal(body.as_str(), "ok")


def request_status_rejection_stays_scoped() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(
        plan, 0, 404
    )
    var scope = SharedScope[Int].prepare(environment.frames, 1)
    var program = request[Int, Environment, type_of(accept), Mapper](
        construction,
        response,
        scope,
        make_request(requests),
        accept,
        Mapper(facts.try_clone()),
    )
    assert_equal(expected(run(program, environment)), -4404)
    assert_equal(facts.value().reads.load(), 0)
    assert_equal(facts.value().closes.load(), 0)
    scope.begin_close(PrimaryOutcome[Int].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    assert_equal(facts.value().closes.load(), 1)
    assert_equal(facts.value().maps.load(), 1)


def fetched(mode: Int, status: Int, expected_error: Int) raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(
        plan, mode, status
    )
    var selected_execution = make_execution(plan, response.cleanup)
    var program = fetch_text[Int, Environment, type_of(accept), Mapper](
        construction,
        response,
        selected_execution,
        make_request(requests),
        accept,
        Mapper(facts.try_clone()),
    )
    assert_equal(facts.value().sends.load(), 0)
    var completed_requests = 1
    if expected_error == 0:
        var body = success(run(program, environment))
        assert_equal(body.as_str(), "ok")
        var reused = success(run(program, environment))
        assert_equal(reused.as_str(), "ok")
        assert_equal(body.as_str(), "ok")
        completed_requests = 2
    else:
        assert_equal(expected(run(program, environment)), expected_error)
    assert_equal(facts.value().sends.load(), Int64(completed_requests))
    assert_equal(facts.value().wrong_input.load(), 0)
    if mode == 6 or mode == 8:
        assert_equal(facts.value().closes.load(), 0)
    else:
        assert_equal(facts.value().closes.load(), Int64(completed_requests))
        assert_equal(facts.value().close_mask.load(), 1)
    if mode == 0 and status == 404:
        assert_equal(facts.value().reads.load(), 0)
    if mode == 3:
        assert_equal(facts.value().maps.load(), 0)
    elif expected_error != 0:
        assert_equal(facts.value().maps.load(), 1)
    if mode == 7:
        assert_equal(
            facts.value().error_code.load(), Int64(MemoryError.ValueTooLarge)
        )
        assert_equal(facts.value().requested.load(), 17)
        assert_equal(facts.value().available.load(), 8)
    if mode == 6:
        assert_equal(facts.value().error_code.load(), 7403)


@fieldwise_init
struct Use(
    Movable,
    UnsafeAuditedCapture,
    def(
        var ResourceValue[HttpResponse[Body, Int]]
    ) -> Effect[Int, Int, Environment],
):
    var construction: EffectConstruction[Int, Environment]
    var fail: Bool

    @staticmethod
    def audit_capture():
        require_owned_capture[EffectConstruction[Int, Environment]]()

    def __call__(
        self, var response: ResourceValue[HttpResponse[Body, Int]]
    ) -> Effect[Int, Int, Environment]:
        if self.fail:
            return Effect[Int, Int, Environment].from_result_once_with_storage(
                self.construction, Outcome[Int, Int].failure(77)
            )
        var status = response.with_value(
            lambda (value: HttpResponse[Body, Int]) -> Int: Int(
                value.status.code
            )
        ).or_else(-1)
        return Effect[Int, Int, Environment].from_result_once_with_storage(
            self.construction, Outcome[Int, Int].success(status)
        )


def lexical_use_and_cleanup_failure() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(plan)
    var selected_execution = make_execution(plan, response.cleanup)
    var program = with_response[
        Int, Int, Environment, type_of(accept), Mapper, Use
    ](
        construction,
        response,
        selected_execution,
        make_request(requests),
        accept,
        Mapper(facts.try_clone()),
        Use(construction.try_clone(), False),
    )
    assert_equal(success(run(program, environment)), 200)
    assert_equal(facts.value().reads.load(), 0)
    assert_equal(facts.value().closes.load(), 1)
    var failed_plan = MemoryPlan(16 * 1024 * 1024)
    var failed_environment, failed_construction, failed_response, failed_requests, failed_facts = setup(
        failed_plan, 5
    )
    var failed_execution = make_execution(failed_plan, failed_response.cleanup)
    var failed = with_response[
        Int, Int, Environment, type_of(accept), Mapper, Use
    ](
        failed_construction,
        failed_response,
        failed_execution,
        make_request(failed_requests),
        accept,
        Mapper(failed_facts.try_clone()),
        Use(failed_construction.try_clone(), True),
    )
    var outcome = run(failed, failed_environment)
    var details: Finalization[Int]
    try:
        _ = outcome^.take()
        raise FailureReason[Int].interrupted()
    except reason:
        try:
            details = reason^.take_finalization()
        except preserved:
            raise Error("expected body failure and native cleanup defects")
    assert_equal(
        details.primary.visit(
            lambda () -> Int: -1,
            lambda (value: Int) -> Int: value,
            lambda (value: Defect) -> Int: -2,
            lambda () -> Int: -3,
            lambda (value: Refusal) -> Int: -4,
            lambda (value: ProviderFailure) -> Int: -5,
        ),
        77,
    )
    assert_equal(details.cleanups.count(), 2)
    for expected_code in [7301, 7302]:
        var cleanup = details.cleanups.pop()
        assert_equal(
            cleanup.value().visit(
                lambda (value: Int) -> Int: -1,
                lambda (value: Defect) -> Int: value.code,
                lambda () -> Int: -2,
                lambda (value: Refusal) -> Int: -3,
                lambda (value: ProviderFailure) -> Int: -4,
            ),
            expected_code,
        )
    assert_equal(failed_facts.value().aborts.load(), 1)
    assert_equal(failed_facts.value().closes.load(), 1)
    assert_equal(failed_facts.value().close_mask.load(), 1)


def response_admission_precedes_send() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, construction, response, requests, facts = setup(
        plan, 0, 200, 0
    )
    var program = http_request[Int, Environment, Mapper](
        construction,
        response,
        make_request(requests),
        Mapper(facts.try_clone()),
    )
    assert_equal(
        expected(run(program, environment)), -1000 - MemoryError.NoSlot
    )
    assert_equal(facts.value().sends.load(), 0)
    assert_equal(facts.value().maps.load(), 0)
    assert_equal(facts.value().closes.load(), 0)


@fieldwise_init
struct DomainError(Movable):
    var code: Int


@fieldwise_init
struct DomainMapper(
    Movable, UnsafeAuditedCapture, def(var FetchFailure) -> DomainError
):
    var mapper: Mapper

    @staticmethod
    def audit_capture():
        require_owned_capture[Mapper]()

    def __call__(self, var error: FetchFailure) -> DomainError:
        return DomainError(self.mapper(error^))


@fieldwise_init
struct DomainUse(
    Movable,
    UnsafeAuditedCapture,
    def(
        var ResourceValue[HttpResponse[Body, Int]]
    ) -> Effect[Int, DomainError, Environment],
):
    var construction: EffectConstruction[DomainError, Environment]

    @staticmethod
    def audit_capture():
        require_owned_capture[EffectConstruction[DomainError, Environment]]()

    def __call__(
        self, var response: ResourceValue[HttpResponse[Body, Int]]
    ) -> Effect[Int, DomainError, Environment]:
        var status = response.with_value(
            lambda (value: HttpResponse[Body, Int]) -> Int: Int(
                value.status.code
            )
        ).or_else(-1)
        return Effect[
            Int, DomainError, Environment
        ].from_result_once_with_storage(
            self.construction, Outcome[Int, DomainError].success(status)
        )


def domain_capacity(error: MemoryError) -> DomainError:
    return DomainError(capacity(error))


def native_marker_and_caller_error_are_independent() raises:
    var plan = MemoryPlan(16 * 1024 * 1024)
    var environment, original, original_response, requests, facts = setup(plan)
    var construction = EffectConstruction[DomainError, Environment](
        original.memory().try_clone(), domain_capacity
    )
    var cleanup = PreparedCleanupConfig[DomainError].new(
        PreparedCleanupPool[DomainError].prepare(plan, 16, 4),
        PreparedMemory(16, 4096),
    )
    var response = HttpResponseContext[DomainError](
        cleanup^,
        original_response.response_failures.try_clone(),
        original_response.memory.try_clone(),
    )
    var raw = Effect[
        HttpResponse[Body, Int], DomainError, Environment
    ].http_request[DomainMapper](
        construction,
        response,
        make_request(requests),
        DomainMapper(Mapper(facts.try_clone())),
    )
    var raw_response = success(run(raw, environment))
    close_owned(raw_response^)
    var scope = SharedScope[DomainError].prepare(environment.frames, 1)
    var program = request[
        DomainError, Environment, type_of(accept), DomainMapper
    ](
        construction,
        response,
        scope,
        make_request(requests),
        accept,
        DomainMapper(Mapper(facts.try_clone())),
    )
    var acquired = success(run(program, environment))
    var reading = text[Body, DomainError, Environment, DomainMapper](
        construction, acquired, DomainMapper(Mapper(facts.try_clone()))
    )
    var body = success(run(reading, environment))
    assert_equal(body.as_str(), "ok")
    scope.begin_close(PrimaryOutcome[DomainError].succeeded())
    var context = RunContext()
    while not scope.poll_close(context):
        pass
    assert_equal(facts.value().closes.load(), 2)
    environment.provider.status = 404
    var rejected_scope = SharedScope[DomainError].prepare(environment.frames, 1)
    var rejecting = request[
        DomainError, Environment, type_of(accept), DomainMapper
    ](
        construction,
        response,
        rejected_scope,
        make_request(requests),
        accept,
        DomainMapper(Mapper(facts.try_clone())),
    )
    var error = expected(run(rejecting, environment))
    assert_equal(error.code, -4404)
    rejected_scope.begin_close(PrimaryOutcome[DomainError].succeeded())
    while not rejected_scope.poll_close(context):
        pass
    assert_equal(facts.value().closes.load(), 3)
    environment.provider.status = 200
    var selected_execution = make_execution(plan, response.cleanup)
    var lexical = with_response[
        Int, DomainError, Environment, type_of(accept), DomainMapper, DomainUse
    ](
        construction,
        response,
        selected_execution,
        make_request(requests),
        accept,
        DomainMapper(Mapper(facts.try_clone())),
        DomainUse(construction.try_clone()),
    )
    assert_equal(success(run(lexical, environment)), 200)
    var fetching = fetch_text[
        DomainError, Environment, type_of(accept), DomainMapper
    ](
        construction,
        response,
        selected_execution,
        make_request(requests),
        accept,
        DomainMapper(Mapper(facts.try_clone())),
    )
    var fetched_body = success(run(fetching, environment))
    assert_equal(fetched_body.as_str(), "ok")
    assert_equal(facts.value().closes.load(), 5)


def main() raises:
    check_http_transport[Transport]()
    raw_acquisition_is_cold_and_reusable()
    scoped_request_then_text()
    request_status_rejection_stays_scoped()
    fetched(0, 200, 0)
    fetched(0, 404, -4404)
    fetched(1, 200, -5000)
    fetched(2, 200, -5000)
    fetched(3, 200, -1000 - MemoryError.ValueTooLarge)
    fetched(6, 200, -3000)
    fetched(7, 200, -2000 - MemoryError.ValueTooLarge)
    fetched(8, 200, -2000 - MemoryError.NoSlot)
    lexical_use_and_cleanup_failure()
    response_admission_precedes_send()
    native_marker_and_caller_error_are_independent()
    print(
        "HTTP public Effect acquisition, status, UTF8, physical refusal and"
        " scoped cleanup: PASS"
    )
