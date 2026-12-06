from effect.concurrent.pub_sub import (
    PreparedPubSub,
    PreparedPublication,
    PubSubError,
)
from effect.concurrent.pub_sub_bound.publications import (
    PreparedCandidateFailure,
    PreparedPublishFactory,
    run_candidate_with_context,
)
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SlotLease,
    SharedSlot,
)
from effect.runtime.poll import RunContext
from effect.runtime.cancellation import Cancellation
from effect.core.outcome import (
    Defect,
    FailureReason,
    Refusal,
    ProviderFailure,
    Finalization,
)
from std.testing import assert_equal, assert_true


def verify_current(hub: PreparedPubSub[Int], expected: Int) raises:
    var view = hub.current()
    assert_equal(view.value(), expected)
    _ = view^


@fieldwise_init
struct CandidateFactory(def() raises PreparedCandidateFailure -> Int):
    var input: SlotLease[Int]
    var calls: SharedSlot[Int]
    var mode: Int

    def __call__(self) raises PreparedCandidateFailure -> Int:
        self.calls._unsafe_mut_pointer()[] += 1
        if self.mode == 1:
            raise PreparedCandidateFailure.policy(
                PubSubError(PubSubError.invalid_policy)
            )
        if self.mode == 2:
            raise PreparedCandidateFailure.defect(
                Defect(91, "candidate construction")
            )
        return self.input.value()


def attach_candidate(
    var publication: PreparedPublication[Int],
    mut context: RunContext,
    var factory: CandidateFactory,
) raises -> PreparedPublishFactory[Int, CandidateFactory]:
    try:
        return run_candidate_with_context(publication^, context, factory^)
    except rejection:
        var error, returned_publication, returned_factory = (
            rejection^.into_parts()
        )
        _ = returned_factory^
        _ = returned_publication^
        raise Error("unexpected candidate attachment refusal: ", error.code)


def expected_code(error: PubSubError) -> Int:
    return error.code


def refused_code(error: Refusal) -> Int:
    return -error.code


def interrupted_code() -> Int:
    return -100


def provider_code(error: ProviderFailure) -> Int:
    return -200


def defect_code(error: Defect) -> Int:
    return 1000 + error.code


def finalization_code(error: Finalization[PubSubError]) -> Int:
    return -300


def factory_attachment() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(1, 1024)
    var subscribers = PreparedMemory(0, 1024)
    var links = PreparedMemory(0, 1024)
    var operations = PreparedMemory(32, 1024)
    var inputs = PreparedMemory(1, 512)
    var counters = PreparedMemory(1, 512)
    var calls = counters.reserve[Int]().initialize(0).share()
    var hub = PreparedPubSub[Int](
        hub_memory, payloads, subscribers, links, BoundedQueueCapacity(1)
    )
    var publication = hub.admit_publication(operations)
    var factory = CandidateFactory(
        inputs.reserve[Int]().initialize(42), calls.try_clone(), 0
    )
    # The state owns its selected memory handle plus its actual cell; with the
    # caller handle, all three allowed owners are occupied before attachment.
    var limited = PreparedMemory(4, 1024, owner_limit=3)
    var source = RunContext()
    source._cancellation = Cancellation.prepare(limited)
    var recovered: Optional[
        Tuple[PreparedPublication[Int], CandidateFactory]
    ] = None
    try:
        var unexpected = run_candidate_with_context(
            publication^, source, factory^
        )
        _ = unexpected^
    except rejection:
        var error, returned_publication, returned_factory = (
            rejection^.into_parts()
        )
        assert_equal(error.code, MemoryError.OwnerLimit)
        recovered = (returned_publication^, returned_factory^)
    assert_true(Bool(recovered))
    assert_equal(calls.value(), 0)
    assert_equal(inputs.usage().active, 1)
    assert_equal(payloads.usage().active, 1)
    assert_true(not source._cancellation.value().is_requested())
    var funded_memory = PreparedMemory(32, 1024)
    var parent = RunContext()
    var funded = parent.try_capture(funded_memory)
    var returned_publication, returned_factory = recovered.take()
    var operation = attach_candidate(
        returned_publication^, funded, returned_factory^
    )
    assert_equal(calls.value(), 0)
    var poll_context = RunContext()
    var ready = operation.poll(poll_context)
    var outcome = ready.take()
    var delivered = -1
    try:
        delivered = outcome^.take().delivered
    except reason:
        _ = reason^
        raise Error("expected publication admission to succeed")
    assert_equal(delivered, 0)
    assert_equal(calls.value(), 1)
    assert_equal(inputs.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    assert_true(not operation.poll(poll_context))

    for mode in range(1, 3):
        var admitted = hub.admit_publication(operations)
        var candidate = CandidateFactory(
            inputs.reserve[Int]().initialize(42), calls.try_clone(), mode
        )
        var failed = attach_candidate(admitted^, funded, candidate^)
        var failure = failed.poll(poll_context)
        var result = failure.take()
        var code = 0
        try:
            _ = result^.take()
        except reason:
            code = reason.visit[Int](
                expected_code,
                refused_code,
                interrupted_code,
                provider_code,
                defect_code,
                finalization_code,
            )
        assert_equal(code, PubSubError.invalid_policy if mode == 1 else 1091)
        assert_equal(inputs.usage().active, 0)
        assert_equal(payloads.usage().active, 0)
    assert_equal(calls.value(), 3)

    var admitted = hub.admit_publication(operations)
    var candidate = CandidateFactory(
        inputs.reserve[Int]().initialize(42), calls.try_clone(), 0
    )
    var cancelled = attach_candidate(admitted^, funded, candidate^)
    funded.request_cancel()
    var cancellation = cancelled.poll(poll_context)
    var result = cancellation.take()
    var interrupted = False
    try:
        _ = result^.take()
    except reason:
        interrupted = reason.is_interrupted()
    assert_true(interrupted)
    assert_equal(calls.value(), 3)
    assert_equal(inputs.usage().active, 0)
    assert_equal(payloads.usage().active, 0)


def main() raises:
    var hub_memory = PreparedMemory(1, 1024)
    var payloads = PreparedMemory(2, 512)
    var subscribers = PreparedMemory(6, 1024)
    var links = PreparedMemory(2, 512)
    # Ordinary publication admission reserves row, 3 buffers and control (5 slots).
    var short_operations = PreparedMemory(4, 1024)
    var funded_operations = PreparedMemory(8, 1024)
    var hub = PreparedPubSub[Int](
        hub_memory,
        payloads,
        subscribers,
        links,
        BoundedQueueCapacity(1),
        retain_current=True,
    )
    hub.initialize_current(0)
    var first = hub.subscribe()
    var second = hub.subscribe()
    var context = RunContext()
    var code = 0
    var memory_code = 0
    try:
        var publication = hub.publish_value(42, short_operations)
        var ready = publication.poll(context)
        var outcome = ready.take()
        _ = outcome^.take()
        _ = publication^
    except error:
        code = error.code
        if error.memory:
            memory_code = error.memory.value().code
    assert_equal(code, PubSubError.memory_refused)
    assert_equal(memory_code, MemoryError.NoSlot)
    verify_current(hub, 0)
    assert_equal(first._unsafe_state.value().queue.size_now(), 0)
    assert_equal(second._unsafe_state.value().queue.size_now(), 0)
    assert_equal(payloads.usage().active, 1)
    assert_equal(links.usage().active, 2)
    assert_equal(short_operations.usage().active, 0)

    var retry = hub.publish_value(84, funded_operations)
    var retried = retry.poll(context)
    var retried_outcome = retried.take()
    assert_equal(retried_outcome^.take().delivered, 2)
    verify_current(hub, 84)
    assert_equal(first._unsafe_state.value().queue.size_now(), 1)
    assert_equal(second._unsafe_state.value().queue.size_now(), 1)
    assert_equal(funded_operations.usage().active, 0)
    _ = retry^
    assert_true(first.close_now())
    assert_true(second.close_now())
    assert_true(hub.shutdown_now(.discard))
    assert_equal(payloads.usage().active, 0)
    factory_attachment()
