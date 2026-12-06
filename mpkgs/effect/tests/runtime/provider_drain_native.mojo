"""Native provider drain waits for actual driver ownership after capacity retires."""
from std.atomic import Atomic
from std.runtime._asyncrt import create_task
from std.testing import assert_equal, assert_false, assert_true
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SharedSlot,
    SlotLease,
)
from effect.runtime.poll import RunContext
from effect.concurrent.latch import PreparedLatch, PreparedLatchWait
from effect.runtime.admission.prepared import PreparedProviderAdmission
from effect.runtime.admission.permits import (
    PreparedDriverPermit,
    PreparedAdmissionPermit,
)
from effect.runtime.admission.drain import PreparedProviderDrain


@fieldwise_init
struct Facts(Movable):
    var finished: Atomic[Int64]
    var driver_retired: Atomic[Int64]
    var accepted_value: Atomic[Int64]


@fieldwise_init
struct DriverWrapper(Movable):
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
    mut drain: PreparedProviderDrain,
    entered: PreparedLatch,
    facts: SharedSlot[Facts],
) -> Bool:
    _ = entered.open()
    var result = __await drain
    var settled = False
    if case .some(var outcome) = result^:
        settled = outcome.is_success()
    facts._unsafe_mut_pointer()[].finished.store(1)
    return settled


__async def started(mut wait: PreparedLatchWait) -> Bool:
    var result = __await wait
    if case .some(var outcome) = result^:
        return outcome.is_success()
    return False


def main() raises:
    var plan = MemoryPlan(65536)
    var admission = PreparedProviderAdmission.prepare(plan, 1, 2)
    # The listener belongs to startup admission, before shutdown is requested.
    var drain = admission.admit_drain()
    var accepted: PreparedAdmissionPermit
    try:
        accepted = admission.admit()
    except:
        raise Error("normal provider admission was refused")
    var capacity, authority = accepted^.split()
    var records = PreparedMemory(1, 256)
    var facts = (
        records.reserve[Facts]()
        .initialize(Facts(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0))))
        .share()
    )
    var payloads = PreparedMemory(1, 128)
    var driver = DriverWrapper(
        authority^, payloads.reserve[Int]().initialize(42), facts.try_clone()
    )
    assert_equal(admission.active(), 1)
    admission.stop_now()
    assert_false(admission.is_open())
    _ = capacity^
    assert_equal(admission.active(), 0)
    var context = RunContext()
    context.request_cancel()
    assert_false(drain.poll_ready(context))
    assert_false(Bool(drain.poll(context)))
    drain.request_interrupt()
    assert_false(drain.poll_ready(context))
    assert_equal(context.mask_depth, 0)
    # The driver and admitted drain retain the real controls after owner loss.
    _ = admission^

    var signals = PreparedMemory(1, 8192)
    var entered = PreparedLatch.prepare(signals, 1)
    var entry_wait = entered.wait()
    var observing = create_task(observe(drain, entered, facts))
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
    _ = drain^
    _ = entry_wait^
    _ = entered^
    assert_equal(signals.usage().active, 0)
    _ = facts^
    assert_equal(records.usage().active, 0)
