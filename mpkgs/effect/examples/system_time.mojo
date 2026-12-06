"""Persist deadlines from caller-supplied native timestamps with exact millis.

These representative timestamps come from the application, not a host clock.
Fractional milliseconds remain typed TimeError failures.
"""
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SlotLease,
)
from effect import SystemTime, UtcMillis, Deadline, TimeError, Duration
from effect.memory.frames import RunFrames


struct StoredBytes:
    pass


struct Work:
    pass


struct Cleanup:
    pass


@fieldwise_init
struct Application(HasMemory):
    var bytes: PreparedMemory
    var delay_ms: UInt64

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.bytes


@fieldwise_init
struct ExampleError(ImplicitlyCopyable):
    var time: Optional[TimeError]
    var runtime_code: Int


def capacity(error: MemoryError) -> ExampleError:
    return ExampleError(None, error.code)


struct Errors(FailurePolicy):
    comptime E = ExampleError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> ExampleError:
        return ExampleError(None, reason.code)

    def interruption(self) -> ExampleError:
        return ExampleError(None, -1)

    def provider_failure(self, reason: ProviderFailure) -> ExampleError:
        return ExampleError(None, -2)

    def defect(self, var reason: Defect) -> ExampleError:
        return ExampleError(None, -3)

    def finalization(
        self, var reason: Finalization[ExampleError]
    ) -> ExampleError:
        return ExampleError(None, -4)


@fieldwise_init
struct PersistedDeadline(Movable):
    var bytes: SlotLease[Array[UInt8, 8]]
    var native: SystemTime


def convert(
    native: SystemTime, mut application: Application
) -> Outcome[PersistedDeadline, ExampleError]:
    var encoded: Array[UInt8, 8]
    var restored: SystemTime
    try:
        var instant = UtcMillis.from_system_time(native)
        var deadline = Deadline.after(
            instant, Duration.from_milliseconds(application.delay_ms)
        )
        encoded = deadline.instant().to_be_bytes()
        var recovered = Deadline.at(UtcMillis.from_be_bytes(encoded))
        restored = recovered.instant().to_system_time()
    except error:
        return .failure(ExampleError(error, 0))
    try:
        # The executing R selects the physical owner of the persisted bytes.
        var bytes = (
            application.memory().reserve[Array[UInt8, 8]]().initialize(encoded^)
        )
        return .success(PersistedDeadline(bytes^, restored))
    except error:
        return .failure(capacity(error))


def main() raises:
    var plan = MemoryPlan(2 * 1024 * 1024)
    var bytes = plan.partition(Partition[StoredBytes](2, 64))
    var work = plan.partition(Partition[Work](64, 8192))
    var cleanup = plan.partition(Partition[Cleanup](32, 8192))
    var application = Application(
        bytes.select(RegionKey[StoredBytes]()).try_clone(), 250
    )
    var construction = EffectConstruction[ExampleError, Application](
        work.select(RegionKey[Work]()).try_clone(), capacity
    )
    var frames = RunFrames(
        work.select(RegionKey[Work]()).try_clone(),
        cleanup.select(RegionKey[Cleanup]()).try_clone(),
    )
    var backing = plan^.seal()
    var supplied = [
        SystemTime(-1, 999_000_000),
        SystemTime(1_700_000_000, 123_000_000),
        SystemTime(0, 1),
    ]
    for native in supplied:
        var recipe = Effect[
            PersistedDeadline, ExampleError, Application
        ]._leaf_with_storage[SystemTime, convert](construction, native)
        # Conversion and byte allocation remain cold until this selected R runs.
        print("recipe constructed for supplied native seconds:", native.tv_sec)
        var result = recipe.run_with_frames(application, frames, Errors())
        try:
            var deadline = result^.take()
            print(
                "stored deadline millis:",
                UtcMillis.from_be_bytes(deadline.bytes.value()).value(),
            )
            print(
                "restored native seconds/nanoseconds:",
                deadline.native.tv_sec,
                deadline.native.tv_nsec,
            )
            _ = deadline^
        except error:
            if case .some(time) = error.time:
                print(
                    "typed TimeError (2 means fractional milliseconds):",
                    time.code,
                )
            else:
                print("execution capacity/status code:", error.runtime_code)
    _ = application^
    _ = construction^
    _ = frames^
    _ = bytes^
    _ = work^
    _ = cleanup^
    _ = backing^
