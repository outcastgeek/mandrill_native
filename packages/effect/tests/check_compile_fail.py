"""Instantiate negative consumers and require their intended diagnostic."""
from dsl_gate_evidence import fingerprint, completed
_gate_before = fingerprint('compile-fail')
from pathlib import Path
import tempfile
import json
import re
import subprocess
import sys

package = Path(__file__).resolve().parents[1]
zig = sys.argv[1] if len(sys.argv) > 1 else "zig"
cases = {
    "private_owned_evidence": "expected owned payload type, found non-owning type: private_owned_fixture.Payload",
    "service_required_pure": "codec requires services and cannot provide pure codec evidence",
    "contradictory_exact_bounds": "invalid static JSON-number bounds",
    "missing_writer_evidence": "codec has no direct JSON writer evidence",
    "empty_alternatives": "alternative definition cannot be empty",
    "invalid_native_field": "native record requires every named field exactly once",
    "wrong_continuation_environment": "Effect.flatMap callback expected parameter *const wrong_continuation_environment.Env; got *wrong_continuation_environment.Env",
    "wrong_ref_modifier": "is missing required 'replacement' (or 'next') field of type u32",
    "native_missing_io": "requires environment R with field 'io' (std.Io or IoTopology)",
    "missing_parallel_engine": "expected 2 argument(s), found 1",
    "reusable_owned_payload": "reusable effect cannot return an owned success payload without explicit cloning or leasing",
    "weak_cache": "WeakCache requires GC ephemeron semantics",
    "owned_layer_service": "Layer service type must be a borrowed record or handle; register owning resources in Scope via Layer.scoped",
    "wrong_success": "Effect.flatMap callback expected parameter u16; got []const u8",
    "wrong_error": "Effect.flatMap: effect error types do not match",
    "wrong_environment": "Effect.flatMap: effect environment type must be void or a struct matching required services",
    "wrong_allocator": "environment field 'allocator' was removed; pass sealed 'memory: Memory' and explicit regions instead",
    "wrong_release": "acquireRelease.release finalizer must accept (A, PrimaryOutcome(E)) [, *const R]",
    "missing_allocator": "Effect.fromOwnedOutcome requires consumer environment R to declare sealed `memory` and `work_region: RegionId`",
    "unhandled_exit": "switch must handle all possibilities",
    "owned_wrong_error": "Effect.flatMapOwned: effect error types do not match",
    "owned_const_source": "cast discards const qualifier",
    "wrong_workflow_effect": "WorkflowBuilder accepts only its described durable steps",
    "incomplete_record_builder": "has no member named 'build'",
    "unpaired_rpc_operation": "protocol members must pair operations with handlers",
    "wrong_rpc_stream_handler": "expected type 'fn (*const i64, T) core.stream.Stream",
    "forged_rpc_descriptor": "an RPC operation needs a stable name",
    "transaction_rejects_effect": "transaction composition accepts only a typed transaction description",
    "memory_arena_reset_forbidden": "no field or member function named 'reset'",
    "memory_pool_value_construct": "'Inner' is not marked 'pub'",
    "memory_frame_pool_alias": "expected type 'memory.frame.FramePool(.cleanup)'",
    "memory_escape_raw_slice": "non-escapable raw pointer or slice []const u8 on effect Effect.run Success channel",
    "memory_escape_raw_ptr": "non-escapable raw pointer or slice *const u32 on effect Effect.run Success channel",
    "memory_plan_underbudget": "comptimePlan: sum of partition capacities exceeds PlanSpec.total",
    "memory_plan_duplicate_region": "comptimePlan: duplicate RegionId in PlanSpec.partitions",
    "memory_plan_bad_alignment": "comptimePlan: PlanSpec.alignment must be a power of two",
    "memory_plan_unknown_metadata": "comptimePlan: PlanSpec.metadata_region does not match any partition",
    "memory_unsealed_run": "environment field 'memory' must have type Memory",
    "memory_forged_owner": "capture rejects forged ResourceValue borrowing evidence",
    "dsl_program_input_escape": "dsl.program dsl.program Success cannot escape BorrowedInput(",
    "io_domain_capability_mismatch": "I/O domain does not support required capability 'cpu_parallel'",
    "io_plan_duplicate_domain": "IoPlanSpec contains duplicate IoDomainId",
    "io_plan_zero_capacity": "IoDomainSpec.maximum_owned must be greater than zero",
    "io_plan_evented_cpu": "evented I/O domain must not advertise cpu_parallel capability",
    "io_control_alias": "non-control I/O domain must not set capabilities.control = true",
    "io_cross_domain_sync": "expected type '*core.scope.Scope(void",
    "io_unsealed_run": "environment field 'io' must have type std.Io or expose 'pub fn controlIo(@This()) std.Io'",
}
dsl_cases = json.loads((package / "tests/dsl_compile_cases.json").read_text())
cases.update({name: entry["diagnostic"] for name, entry in dsl_cases.items()})
cases["dsl_program_resource_escape"] = "dsl.program dsl.program Success cannot escape ResourceValue("
def intended_diagnostic(stderr, diagnostic):
    messages = re.findall(r"^.*?: (?:error|note): (.*)$", stderr, re.MULTILINE)
    return any(diagnostic in message for message in messages)

# HAR-03: an unrelated syntax failure is a harness failure, even when the
# expected words appear in source. This is part of the existing negative gate.
with tempfile.TemporaryDirectory(prefix="effect-negative-harness-") as temporary:
    malformed = Path(temporary) / "unrelated.zig"
    malformed.write_text("// " + next(iter(cases.values())) + "\npub fn main( {\n")
    unrelated = subprocess.run([zig, "build-exe", "-fno-emit-bin", str(malformed)], cwd=package, capture_output=True, text=True)
    if unrelated.returncode == 0 or intended_diagnostic(unrelated.stderr, next(iter(cases.values()))):
        raise SystemExit("negative harness accepted an unrelated syntax failure")

for name, diagnostic in cases.items():
    checked = subprocess.run(
        [zig, "build-exe", "-fno-emit-bin", "--dep", "effect",
         f"-Mroot={package / 'tests' / 'compile_fail' / (name + '.zig')}",
         f"-Meffect={package / 'src' / 'root.zig'}"],
        cwd=package, capture_output=True, text=True,
    )
    if checked.returncode == 0 or not intended_diagnostic(checked.stderr, diagnostic):
        sys.exit(f"{name}: expected compiler rejection containing {diagnostic!r}\n{checked.stderr}")
    print(f"{name}: rejected for the intended reason")

for name, entry in dsl_cases.items():
    companion = package / entry["valid_companion"]
    checked = subprocess.run([zig, "build-exe", "-fno-emit-bin", "--dep", "effect", f"-Mroot={companion}", f"-Meffect={package / 'src/root.zig'}"], cwd=package, capture_output=True, text=True)
    if checked.returncode != 0:
        sys.exit(f"{name}: valid companion failed independently\n{checked.stderr}")
    print(f"{name}: valid companion compiled independently")

completed('compile-fail', 'shared', _gate_before)
