from effect.scope.owner import ScopedOperation
from effect.runtime.async_run import (
    PendingOperation,
    RunContext,
    unsafe_owned_run,
)
from effect.memory.storage import PreparedMemory
from effect.core.outcome import Outcome
from std.testing import assert_equal, assert_false, assert_true

comptime Events = Pointer[Int, MutUnsafeUntrackedOrigin]


@fieldwise_init
struct Resource(Movable):
    var events: Events


@fieldwise_init
struct Acquire(PendingOperation):
    comptime A = Resource
    comptime E = Int
    var events: Events
    var cancel_on_success: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Resource, Int]]:
        self.events[unsafe_offset=0] += 1
        if self.events[unsafe_offset=4] and not self.events[unsafe_offset=5]:
            return None
        if self.cancel_on_success:
            context.request_cancel()
        return Outcome[Resource, Int].success(Resource(self.events))

    def cancelled(self) -> Int:
        return 71

    def driver_lost(self) -> Int:
        return 72

    def request_interrupt(mut self):
        self.events[unsafe_offset=5] += 1

    def settle_driver_loss_outcome(mut self) -> Outcome[Resource, Int]:
        self.events[unsafe_offset=9] += 1
        return Outcome[Resource, Int].success(Resource(self.events))


@fieldwise_init
struct Use(PendingOperation):
    comptime A = Int
    comptime E = Int
    var events: Events

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        self.events[unsafe_offset=1] += 1
        if self.events[unsafe_offset=6] and not self.events[unsafe_offset=7]:
            return None
        return Outcome[Int, Int].success(42)

    def cancelled(self) -> Int:
        return 71

    def driver_lost(self) -> Int:
        return 72

    def request_interrupt(mut self):
        self.events[unsafe_offset=7] += 1

    def settle_driver_loss_outcome(mut self) -> Outcome[Int, Int]:
        self.events[unsafe_offset=10] += 1
        return Outcome[Int, Int].success(42)


@fieldwise_init
struct Release(PendingOperation):
    comptime A = NoneType
    comptime E = Int
    var resource: Resource

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Int]]:
        if context.interrupted():
            return Outcome[NoneType, Int].failure(99)
        if not self.resource.events[unsafe_offset=3]:
            return None
        self.resource.events[unsafe_offset=2] += 1
        if self.resource.events[unsafe_offset=3] == 2:
            return Outcome[NoneType, Int].failure(5)
        return Outcome[NoneType, Int].success(None)

    def cancelled(self) -> Int:
        return 71

    def driver_lost(self) -> Int:
        return 72

    def request_interrupt(mut self):
        self.resource.events[unsafe_offset=8] += 1

    def settle_driver_loss_outcome(mut self) -> Outcome[NoneType, Int]:
        self.resource.events[unsafe_offset=11] += 1
        self.resource.events[unsafe_offset=2] += 1
        if self.resource.events[unsafe_offset=3] == 2:
            return Outcome[NoneType, Int].failure(5)
        return Outcome[NoneType, Int].success(None)


def use_resource(resource: Resource) -> Use:
    return Use(resource.events)


def release_resource(
    var resource: Resource, body: Outcome[Int, Int]
) -> Release:
    resource.events[unsafe_offset=12] += 1
    return Release(resource^)


def cleanup_failure(
    var body: Outcome[Int, Int], var error: Int
) -> Outcome[Int, Int]:
    var primary = 0
    try:
        _ = body^.take()
    except original:
        primary = original
    return Outcome[Int, Int].failure(primary * 100 + error)


def acquire_poll(
    mut operation: Acquire, mut context: RunContext
) -> Optional[Outcome[Resource, Int]]:
    return operation.poll(context)


def use_poll(
    mut operation: Use, mut context: RunContext
) -> Optional[Outcome[Int, Int]]:
    return operation.poll(context)


def release_poll(
    mut operation: Release, mut context: RunContext
) -> Optional[Outcome[NoneType, Int]]:
    return operation.poll(context)


def cancelled() -> Int:
    return 71


def driver_lost() -> Int:
    return 72


def check_interrupt_forwarding(acquiring: Bool) raises:
    # 4/6 suspend acquisition/use; 5/7/8 count phase interrupts.
    var events = [
        0,
        0,
        0,
        0,
        Int(acquiring),
        0,
        Int(not acquiring),
        0,
        0,
        0,
        0,
        0,
        0,
    ]
    var pointer = Events(unsafe_from_address=Int(Pointer(to=events)))
    var operation = ScopedOperation[
        Int,
        Int,
        Resource,
        Acquire,
        Use,
        Release,
        acquire_poll,
        use_resource,
        use_poll,
        release_resource,
        release_poll,
        cleanup_failure,
        cancelled,
        driver_lost,
    ](Acquire(pointer, False))
    var context = RunContext()
    assert_false(Bool(operation.poll(context)))
    operation.request_interrupt()
    operation.request_interrupt()
    assert_false(Bool(operation.poll(context)))
    assert_true(context.interrupted())
    assert_equal(events[5], Int(acquiring))
    assert_equal(events[7], Int(not acquiring))
    assert_equal(events[1], 0 if acquiring else 2)
    operation.request_interrupt()
    assert_false(Bool(operation.poll(context)))
    assert_equal(events[5], Int(acquiring))
    assert_equal(events[7], Int(not acquiring))
    assert_equal(events[8], 0)
    events[3] = 1
    var result = operation.poll(context)
    assert_true(Bool(result))
    var observed = 0
    try:
        _ = result.take().take()
    except error:
        observed = error
    assert_equal(observed, 71)
    assert_equal(events[2], 1)
    assert_equal(events[8], 0)
    assert_false(Bool(operation.poll(context)))
    assert_equal(events[2], 1)


def check_driver_loss(stage: Int) raises:
    # 9/10/11 count phase settlements; 12 counts release construction.
    var events = [
        0,
        0,
        0,
        0,
        Int(stage == 1),
        0,
        Int(stage == 2),
        0,
        0,
        0,
        0,
        0,
        0,
    ]
    var pointer = Events(unsafe_from_address=Int(Pointer(to=events)))
    var operation = ScopedOperation[
        Int,
        Int,
        Resource,
        Acquire,
        Use,
        Release,
        acquire_poll,
        use_resource,
        use_poll,
        release_resource,
        release_poll,
        cleanup_failure,
        cancelled,
        driver_lost,
    ](Acquire(pointer, False))
    var context = RunContext()
    if stage != 0:
        assert_false(Bool(operation.poll(context)))
    if stage == 4:
        events[3] = 2
    var acquire_calls = events[0]
    var use_calls = events[1]
    var settled = operation.settle_driver_loss_outcome()
    var observed = 0
    try:
        observed = settled^.take()
    except error:
        observed = error
    assert_equal(observed, 72 if stage < 2 else (5 if stage == 4 else 42))
    assert_equal(events[9], Int(stage == 1))
    assert_equal(events[10], Int(stage == 2))
    assert_equal(events[11], Int(stage != 0))
    assert_equal(events[12], Int(stage != 0))
    assert_equal(events[2], Int(stage != 0))
    assert_equal(events[0], acquire_calls)
    assert_equal(events[1], use_calls)
    assert_equal(operation.settle_driver_loss(), 72)
    assert_equal(events[9], Int(stage == 1))
    assert_equal(events[10], Int(stage == 2))
    assert_equal(events[11], Int(stage != 0))
    assert_equal(events[12], Int(stage != 0))
    assert_false(Bool(operation.poll(context)))


def main() raises:
    for stage in range(5):
        check_driver_loss(stage)
    check_interrupt_forwarding(True)
    check_interrupt_forwarding(False)
    var events = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    var pointer = Events(unsafe_from_address=Int(Pointer(to=events)))
    var memory = PreparedMemory(3, 1024)
    var operation = ScopedOperation[
        Int,
        Int,
        Resource,
        Acquire,
        Use,
        Release,
        acquire_poll,
        use_resource,
        use_poll,
        release_resource,
        release_poll,
        cleanup_failure,
        cancelled,
        driver_lost,
    ](Acquire(pointer, True))
    var driver, observer = unsafe_owned_run(memory, operation^)
    assert_false(driver.poll())
    assert_false(observer.is_ready())
    assert_equal(events[0], 1)
    assert_equal(events[1], 0)
    assert_equal(events[2], 0)
    assert_false(driver.poll())
    events[3] = 1
    assert_true(driver.poll())
    assert_equal(events[2], 1)
    assert_true(driver.poll())
    assert_equal(events[2], 1)
    var result = observer.poll()
    assert_true(Bool(result))
    try:
        var value = result.take().take()
        _ = value
        raise 123
    except error:
        var observed = error
        assert_equal(observed, 71)
    _ = driver^
    _ = observer^
    assert_equal(memory.usage().active, 0)
    events[0] = 0
    events[1] = 0
    events[2] = 0
    events[3] = 2
    var second = ScopedOperation[
        Int,
        Int,
        Resource,
        Acquire,
        Use,
        Release,
        acquire_poll,
        use_resource,
        use_poll,
        release_resource,
        release_poll,
        cleanup_failure,
        cancelled,
        driver_lost,
    ](Acquire(pointer, True))
    var driver2, observer2 = unsafe_owned_run(memory, second^)
    assert_true(driver2.poll())
    assert_equal(events[2], 1)
    var failed = observer2.poll()
    var observed = 0
    try:
        _ = failed.take().take()
    except error:
        observed = error
    assert_equal(observed, 7105)
    _ = events
