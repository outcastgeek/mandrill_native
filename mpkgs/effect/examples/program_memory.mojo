"""Process-first allocation authority and typed application partitions."""

from std.sys import size_of
from effect.memory import (
    ProgramAllocator,
    MemoryPlan,
    Partition,
    Region,
    RegionKey,
    SlotLease,
    BufferLease,
    MemoryError,
)


struct Jobs:
    pass


struct Scratch:
    pass


@fieldwise_init
struct Job(Movable):
    var id: Int
    var attempts: Int


trait HasJobs(Movable):
    def jobs(ref self) -> ref[self] Region[Jobs]:
        ...


trait HasScratch(Movable):
    def scratch(ref self) -> ref[self] Region[Scratch]:
        ...


@fieldwise_init
struct Environment(HasJobs, HasScratch):
    var job_storage: Region[Jobs]
    var scratch_storage: Region[Scratch]

    def jobs(ref self) -> ref[self] Region[Jobs]:
        return self.job_storage

    def scratch(ref self) -> ref[self] Region[Scratch]:
        return self.scratch_storage


def admit[
    R: HasJobs
](environment: R, var job: Job,) raises MemoryError -> SlotLease[Job]:
    ref memory = environment.jobs().select(RegionKey[Jobs]())
    return memory.reserve[Job]().initialize(job^)


def workspace[
    R: HasScratch
](environment: R, size: Int,) raises MemoryError -> BufferLease:
    ref memory = environment.scratch().select(RegionKey[Scratch]())
    return memory.allocate_bytes(size)


def main() raises:
    # Eagerly prepare the bounded process authority before constructing R.
    # This budget includes the adapter and root bookkeeping. No custom hook
    # or global callback installation is part of this example.
    var program = ProgramAllocator.with_process_root(256 * 1024, 256, 4096)
    guard case .some(var active) = program.active_region() else:
        raise MemoryError(MemoryError.MissingRuntimeStorage)
    guard case .some(alignment) = program.active_alignment() else:
        raise MemoryError(MemoryError.MissingRuntimeStorage)
    var plan = MemoryPlan(32 * 1024, backing=active, alignment=alignment)
    var jobs = plan.partition(Partition[Jobs](2, size_of[Job]()))
    var scratch = plan.partition(Partition[Scratch](4, 64))
    var sealed = plan^.seal()
    var environment = Environment(jobs^, scratch^)

    var before = program.usage()
    try:
        var job = admit(environment, Job(17, 0))
        var bytes = workspace(environment, 32)
        # Both owning leases return their cells before R and its plan retire.
        _ = bytes^
        _ = job^
    except error:
        print("Application partition admission refused:", error.code)
    var explicit_usage = program.usage()
    ref job_memory = environment.jobs().select(RegionKey[Jobs]())
    var application_usage = job_memory.usage()

    # Only calls through the adapter interface affect its traffic counters.
    # Direct, R-selected region reservations above remain independently metered.
    var raw = program.unsafe_allocate(96, 16)
    program.unsafe_deallocate(raw)
    var adapter_usage = program.usage()
    print("Selected root alignment:", alignment)
    print(
        "Typed job-region high-water payload:", application_usage.peak_payload
    )
    print(
        "Adapter calls during explicit R allocation:",
        explicit_usage.allocation_calls - before.allocation_calls,
    )
    print(
        "Adapter calls after its own allocation:",
        adapter_usage.allocation_calls,
    )
    print("Adapter live payload after return:", adapter_usage.live_payload)
    print("Process reserved bytes:", adapter_usage.process_reserved)
    _ = environment^
    _ = sealed^
    _ = active^
    _ = program^
