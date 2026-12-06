"""Ordinary provider ownership, selected-memory admission and native drain."""
from std.atomic import Atomic
from std.runtime._asyncrt import create_task
from std.testing import assert_equal, assert_false, assert_true
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    SlotLease,
)
from effect.concurrent.latch import PreparedLatch, PreparedLatchWait
from effect.runtime.poll import RunContext
from effect.runtime.admission.capacity import AdmissionCapacity
from effect.runtime.admission.errors import AdmissionError
from effect.runtime.admission.ordinary import ProviderAdmission
from effect.runtime.admission.ordinary_drain import (
    ProviderDrain,
    ProviderDrainWait,
)
from effect.runtime.admission.permits import (
    PreparedAdmissionPermit,
    PreparedDriverPermit,
)


def admit(provider: ProviderAdmission) raises -> PreparedAdmissionPermit:
    try:
        return provider.admit()
    except:
        raise Error("expected ordinary provider admission")


def refused(provider: ProviderAdmission, expected: AdmissionError) raises:
    var before = provider.active()
    var rejected = False
    try:
        var unexpected = provider.admit()
        _ = unexpected^
    except error:
        assert_equal(
            error.visit(
                lambda (memory: MemoryError) -> Int: -memory.code,
                lambda (admission: AdmissionError) -> Int: admission.code,
            ),
            expected.code,
        )
        rejected = True
    assert_true(rejected)
    assert_equal(provider.active(), before)


def listener_refused(drain: ProviderDrain) raises:
    var rejected = False
    try:
        var unexpected = drain.wait()
        _ = unexpected^
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        rejected = True
    assert_true(rejected)


def reserve_before_capacity() raises:
    var memory = PreparedMemory(1, ProviderAdmission.nested_storage_bytes(1))
    var abandoned = ProviderAdmission.reserve(memory, 1)
    assert_equal(memory.usage().active, 1)
    _ = abandoned^
    assert_equal(memory.usage().active, 0)
    var reserved = ProviderAdmission.reserve(memory, 1)
    var before = memory.usage()
    var provider = reserved^.initialize(AdmissionCapacity.bounded(1))
    assert_equal(memory.usage().attempts, before.attempts)
    assert_equal(memory.usage().active, before.active)
    assert_true(provider.is_open())
    assert_equal(provider.active(), 0)
    var drain = provider^.stop_owned()
    var ready = drain.wait()
    var context = RunContext()
    var ready_result = ready.poll(context)
    assert_true(ready_result.take().is_success())
    _ = ready^
    _ = drain^
    assert_equal(memory.usage().active, 0)


def bounded_shared_stop() raises:
    var memory = PreparedMemory(1, ProviderAdmission.nested_storage_bytes(1))
    var provider = ProviderAdmission.prepare(
        memory, AdmissionCapacity.bounded(1), 1
    )
    var alias = provider.try_clone()
    var first = admit(provider)
    assert_equal(alias.active(), 1)
    refused(alias, AdmissionError.Full)
    var capacity, driver = first^.split()
    capacity.retire()
    capacity.retire()
    assert_equal(alias.active(), 0)
    var replacement = admit(alias)
    var next_capacity, next_driver = replacement^.split()
    var drain = alias.try_stop()
    assert_false(provider.is_open())
    assert_false(alias.is_open())
    refused(provider, AdmissionError.Closed)
    var wait = drain.wait()
    var context = RunContext()
    context.request_cancel()
    wait.request_interrupt()
    wait.request_interrupt()
    assert_false(Bool(wait.poll(context)))
    listener_refused(drain)
    assert_false(provider.is_open())
    assert_equal(provider.active(), 1)
    next_capacity.retire()
    assert_equal(alias.active(), 0)
    refused(alias, AdmissionError.Closed)
    assert_false(wait.poll_ready(context))
    driver.retire()
    driver.retire()
    assert_false(wait.poll_ready(context))
    _ = wait^
    var retry = drain.wait()
    assert_false(retry.poll_ready(context))
    assert_equal(context.mask_depth, 0)
    next_driver.retire()
    var retry_result = retry.poll(context)
    assert_true(retry_result.take().is_success())
    assert_true(retry.poll_ready(context))
    # Readiness no longer needs a listener, even while retry owns the sole row.
    var immediate = drain.wait()
    var immediate_result = immediate.poll(context)
    assert_true(immediate_result.take().is_success())
    refused(provider, AdmissionError.Closed)
    assert_equal(provider.active(), 0)
    _ = immediate^
    _ = retry^
    _ = drain^
    _ = alias^
    _ = provider^
    assert_equal(memory.usage().active, 0)


def unbounded_and_zero_listeners() raises:
    var plan = MemoryPlan(65536)
    var unbounded = AdmissionCapacity.unbounded()
    assert_false(Bool(unbounded.maximum()))
    var provider = ProviderAdmission.prepare(plan, unbounded, 0)
    var first = admit(provider)
    var second = admit(provider)
    assert_equal(provider.active(), 2)
    var first_capacity, first_driver = first^.split()
    var second_capacity, second_driver = second^.split()
    var alias = provider.try_clone()
    var drain = provider^.stop_owned()
    listener_refused(drain)
    assert_false(alias.is_open())
    assert_equal(alias.active(), 2)
    first_capacity.retire()
    second_capacity.retire()
    assert_equal(alias.active(), 0)
    refused(alias, AdmissionError.Closed)
    listener_refused(drain)
    first_driver.retire()
    listener_refused(drain)
    second_driver.retire()
    var ready = drain.wait()
    var context = RunContext()
    var ready_result = ready.poll(context)
    assert_true(ready_result.take().is_success())
    refused(alias, AdmissionError.Closed)
    assert_equal(alias.active(), 0)
    _ = ready^
    _ = drain^
    _ = alias^


@fieldwise_init
struct Facts(Movable):
    var finished: Atomic[Int64]
    var driver_retired: Atomic[Int64]
    var accepted_value: Atomic[Int64]


@fieldwise_init
struct Driver(Movable):
    var authority: PreparedDriverPermit
    var accepted: SlotLease[Int]
    var facts: SharedSlot[Facts]

    def __deinit__(deinit self):
        self.facts._unsafe_mut_pointer()[].accepted_value.store(
            Int64(self.accepted.value())
        )
        _ = self.accepted^
        self.facts._unsafe_mut_pointer()[].driver_retired.store(1)
        _ = self.authority^


__async def observe(
    mut wait: ProviderDrainWait,
    entered: PreparedLatch,
    facts: SharedSlot[Facts],
) -> Bool:
    _ = entered.open()
    var ready = __await wait
    var settled = False
    if case .some(var outcome) = ready^:
        settled = outcome.is_success()
    facts._unsafe_mut_pointer()[].finished.store(1)
    return settled


__async def started(mut wait: PreparedLatchWait) -> Bool:
    var ready = __await wait
    if case .some(var outcome) = ready^:
        return outcome.is_success()
    return False


def native_drain() raises:
    var memory = PreparedMemory(1, ProviderAdmission.nested_storage_bytes(1))
    var provider = ProviderAdmission.try_new(
        memory, AdmissionCapacity.bounded(1), 1
    )
    var accepted = admit(provider)
    var capacity, authority = accepted^.split()
    var records = PreparedMemory(1, 256)
    var facts = (
        records.reserve[Facts]()
        .initialize(
            Facts(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    var payloads = PreparedMemory(1, 128)
    var driver = Driver(
        authority^,
        payloads.reserve[Int]().initialize(42),
        facts.try_clone(),
    )
    var drain = provider.stop()
    capacity.retire()
    assert_equal(provider.active(), 0)
    refused(provider, AdmissionError.Closed)
    var wait = drain.wait()
    var context = RunContext()
    assert_false(wait.poll_ready(context))
    _ = provider^
    _ = drain^
    assert_equal(memory.usage().active, 1)
    var signals = PreparedMemory(1, 8192)
    var entered = PreparedLatch.prepare(signals, 1)
    var entry_wait = entered.wait()
    var observing = create_task(observe(wait, entered, facts))
    var entering = create_task(started(entry_wait))
    var did_enter = entering.wait()
    var finished_before_release = facts.value().finished.load()
    var retired_before_release = facts.value().driver_retired.load()
    var payload_before_release = payloads.usage().active
    _ = driver^
    var settled = observing.wait()
    assert_true(did_enter)
    assert_equal(finished_before_release, 0)
    assert_equal(retired_before_release, 0)
    assert_equal(payload_before_release, 1)
    assert_true(settled)
    assert_equal(facts.value().finished.load(), 1)
    assert_equal(facts.value().driver_retired.load(), 1)
    assert_equal(facts.value().accepted_value.load(), 42)
    assert_equal(payloads.usage().active, 0)
    _ = wait^
    _ = entry_wait^
    _ = entered^
    assert_equal(signals.usage().active, 0)
    assert_equal(memory.usage().active, 0)
    _ = facts^
    assert_equal(records.usage().active, 0)


def main() raises:
    reserve_before_capacity()
    bounded_shared_stop()
    unbounded_and_zero_listeners()
    native_drain()
    print(
        "ordinary admission: selected reservation, shared closure and native"
        " driver drain passed"
    )
